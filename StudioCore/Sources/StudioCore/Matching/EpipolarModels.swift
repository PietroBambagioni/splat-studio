import simd

// Epipolar geometry in double precision: the Sampson error, the models COLMAP 4.2.1 fits to a pair
// (`estimators/two_view_geometry.cc`) and their refinement (`estimators/cost_functions/tiny_sampson_error.h`,
// `optim/tiny_solver.h`). COLMAP has an estimator for each case; here every model gives a fundamental
// matrix and its derivatives, and one solver refines them all.

/// A match as (x1, y1, x2, y2).
typealias PointPair = SIMD4<Double>

func crossMatrix(_ v: SIMD3<Double>) -> double3x3 {
    double3x3(columns: (SIMD3(0, v.z, -v.y), SIMD3(-v.z, 0, v.x), SIMD3(v.y, -v.x, 0)))
}

/// The squared Sampson error of x2ᵀ F x1 = 0, in the unit of the points.
func squaredSampsonError(_ f: double3x3, _ x1: SIMD2<Double>, _ x2: SIMD2<Double>) -> Double {
    let line2 = f.columns.0 * x1.x + f.columns.1 * x1.y + f.columns.2
    let h2 = SIMD3(x2, 1)
    let line1 = SIMD2(simd_dot(f.columns.0, h2), simd_dot(f.columns.1, h2))
    let value = simd_dot(line2, h2)
    let gradient = line2.x * line2.x + line2.y * line2.y + simd_length_squared(line1)
    return gradient > 0 ? value * value / gradient : .infinity
}

/// Eigenvalues and eigenvectors (as rows) of a symmetric matrix, row-major, by cyclic Jacobi rotations.
func symmetricEigen(_ matrix: [Double], size n: Int) -> (values: [Double], vectors: [[Double]]) {
    var a = matrix
    var v = (0..<n).map { row in (0..<n).map { $0 == row ? 1.0 : 0 } }
    for _ in 0..<30 {
        var offDiagonal = 0.0, diagonal = 0.0
        for i in 0..<n {
            diagonal += a[i * n + i] * a[i * n + i]
            for j in (i + 1)..<n { offDiagonal += a[i * n + j] * a[i * n + j] }
        }
        guard offDiagonal > 1e-30 * diagonal else { break }
        for p in 0..<(n - 1) {
            for q in (p + 1)..<n where a[p * n + q] != 0 {
                let theta = (a[q * n + q] - a[p * n + p]) / (2 * a[p * n + q])
                let t = (theta < 0 ? -1 : 1) / (abs(theta) + (theta * theta + 1).squareRoot())
                let c = 1 / (t * t + 1).squareRoot(), s = t * c
                for k in 0..<n {
                    (a[k * n + p], a[k * n + q]) = (c * a[k * n + p] - s * a[k * n + q], s * a[k * n + p] + c * a[k * n + q])
                }
                for k in 0..<n {
                    (a[p * n + k], a[q * n + k]) = (c * a[p * n + k] - s * a[q * n + k], s * a[p * n + k] + c * a[q * n + k])
                }
                for k in 0..<n { (v[p][k], v[q][k]) = (c * v[p][k] - s * v[q][k], s * v[p][k] + c * v[q][k]) }
            }
        }
    }
    return ((0..<n).map { a[$0 * n + $0] }, v)
}

/// The closest rank-2 factorization U diag(s1, s2, 0) Vᵀ of a 3×3 matrix, with U and V rotations.
/// Nil if the matrix has rank below 2 or is not finite.
func rankTwoFactors(_ m: double3x3) -> (u: double3x3, s: SIMD2<Double>, v: double3x3)? {
    let gram = m.transpose * m
    let entries = (0..<9).map { gram[$0 / 3][$0 % 3] }
    guard entries.allSatisfy(\.isFinite) else { return nil }
    let (values, vectors) = symmetricEigen(entries, size: 3)
    let order = values.indices.sorted { values[$0] > values[$1] }
    let v1 = SIMD3(vectors[order[0]]), v2 = SIMD3(vectors[order[1]])
    var u1 = m * v1, u2 = m * v2
    let s1 = simd_length(u1)
    guard s1 > 0 else { return nil }
    u1 /= s1
    u2 -= u1 * simd_dot(u1, u2)
    let s2 = simd_length(u2)
    guard s2 > 1e-12 * s1 else { return nil }
    u2 /= s2
    return (double3x3(columns: (u1, u2, simd_cross(u1, u2))), SIMD2(s1, s2), double3x3(columns: (v1, v2, simd_cross(v1, v2))))
}

/// A fundamental matrix with a parameterization of its degrees of freedom, at most 8.
protocol EpipolarModel {
    var parameterCount: Int { get }
    /// F in x2ᵀ F x1 = 0, for points centered on the principal points.
    var matrix: double3x3 { get }
    /// dF/dp of the nine entries, column-major; each has one lane per parameter.
    var derivatives: InlineArray<9, SIMD8<Double>> { get }
    /// The model after a step in its parameters.
    func moved(by delta: SIMD8<Double>) -> Self
}

private func rotation(_ v: SIMD3<Double>) -> double3x3 {
    let angle = simd_length(v)
    return angle > 0 ? double3x3(simd_quatd(angle: angle, axis: v / angle)) : matrix_identity_double3x3
}

private let axes = [SIMD3<Double>(1, 0, 0), SIMD3(0, 1, 0), SIMD3(0, 0, 1)]

private func stacked(_ matrices: [double3x3]) -> InlineArray<9, SIMD8<Double>> {
    var result = InlineArray<9, SIMD8<Double>>(repeating: .zero)
    for (parameter, m) in matrices.enumerated() {
        for column in 0..<3 { for row in 0..<3 { result[3 * column + row][parameter] = m[column][row] } }
    }
    return result
}

/// A relative pose and the focal lengths of the two views: F = K2⁻ᵀ [t]ₓ R K1⁻¹. The focals are
/// refined as logarithms, which keeps them positive.
struct PoseModel: EpipolarModel {
    /// The focals to estimate; `shared` is one for both views.
    enum Unknown { case none, shared, first, second }

    /// The shortest focal length an estimate may take, in units of the image size: a view of 127° along the
    /// long side. Without it random matches are often explained by a focal of a few pixels, which COLMAP's
    /// solver rarely proposes.
    static let minFocal = 0.25

    var rotation: double3x3
    /// Unit length.
    var translation: SIMD3<Double>
    var logFocals: SIMD2<Double>
    let unknown: Unknown

    var parameterCount: Int { unknown == .none ? 5 : 6 }

    var essential: double3x3 { crossMatrix(translation) * rotation }

    private var inverseFocals: SIMD2<Double> { SIMD2(exp(-logFocals.x), exp(-logFocals.y)) }

    private func scaled(_ e: double3x3, by k: SIMD2<Double>) -> double3x3 {
        let left = SIMD3(k.y, k.y, 1)
        return double3x3(columns: (e.columns.0 * left * k.x, e.columns.1 * left * k.x, e.columns.2 * left))
    }

    var matrix: double3x3 { scaled(essential, by: inverseFocals) }

    /// Two directions orthogonal to the translation and to each other.
    private var tangent: (SIMD3<Double>, SIMD3<Double>) {
        let smallest = axes.min { abs(simd_dot($0, translation)) < abs(simd_dot($1, translation)) }!
        let first = simd_normalize(simd_cross(translation, smallest))
        return (first, simd_cross(translation, first))
    }

    var derivatives: InlineArray<9, SIMD8<Double>> {
        let k = inverseFocals, e = essential, (b1, b2) = tangent
        var result = axes.map { scaled(e * crossMatrix($0), by: k) }
        result += [b1, b2].map { scaled(crossMatrix($0) * rotation, by: k) }
        let f = scaled(e, by: k)
        let first = double3x3(columns: (-f.columns.0, -f.columns.1, .zero))
        let rows = SIMD3<Double>(-1, -1, 0)
        let second = double3x3(columns: (f.columns.0 * rows, f.columns.1 * rows, f.columns.2 * rows))
        switch unknown {
        case .none: break
        case .shared: result.append(first + second)
        case .first: result.append(first)
        case .second: result.append(second)
        }
        return stacked(result)
    }

    func moved(by delta: SIMD8<Double>) -> PoseModel {
        let (b1, b2) = tangent
        var model = self
        model.rotation = rotation * StudioCore.rotation(SIMD3(delta[0], delta[1], delta[2]))
        model.translation = simd_normalize(translation + b1 * delta[3] + b2 * delta[4])
        switch unknown {
        case .none: break
        case .shared: model.logFocals += SIMD2(repeating: delta[5])
        case .first: model.logFocals.x += delta[5]
        case .second: model.logFocals.y += delta[5]
        }
        if unknown != .none { model.logFocals.clamp(lowerBound: SIMD2(repeating: log(Self.minFocal)), upperBound: SIMD2(repeating: .infinity)) }
        return model
    }

    /// The pose closest to a fundamental matrix. `focals` are the known ones; an unknown focal is the
    /// one that brings the singular values of the essential matrix closest to each other, as they must
    /// be equal. Points are in units of the image size, so the search covers any lens.
    init?(fundamental f: double3x3, focals: SIMD2<Double>, unknown: Unknown) {
        func essential(_ focals: SIMD2<Double>) -> double3x3 { Self.scaled(f, focals) }
        func candidate(_ focal: Double) -> SIMD2<Double> {
            switch unknown {
            case .none: focals
            case .shared: SIMD2(focal, focal)
            case .first: SIMD2(focal, focals.y)
            case .second: SIMD2(focals.x, focal)
            }
        }
        var best = focals
        if unknown != .none {
            var highest = -Double.infinity
            for step in 0..<48 {  // up to 8 image sizes
                let focals = candidate(Self.minFocal * pow(32, Double(step) / 47))
                let e = essential(focals)
                // 4 s1² s2² / (s1² + s2²)², which is 1 when the singular values are equal.
                let gram = e.transpose * e
                let trace = gram[0][0] + gram[1][1] + gram[2][2]
                let squares = simd_length_squared(gram.columns.0) + simd_length_squared(gram.columns.1) + simd_length_squared(gram.columns.2)
                let equality = 2 * (1 - squares / (trace * trace))
                if equality > highest { (highest, best) = (equality, focals) }
            }
        }
        guard let (u, _, v) = rankTwoFactors(essential(best)) else { return nil }
        let quarterTurn = double3x3(columns: (SIMD3(0, 1, 0), SIMD3(-1, 0, 0), SIMD3(0, 0, 1)))
        rotation = u * quarterTurn * v.transpose
        translation = u.columns.2
        logFocals = SIMD2(log(best.x), log(best.y))
        self.unknown = unknown
    }

    init(rotation: double3x3, translation: SIMD3<Double>, logFocals: SIMD2<Double>, unknown: Unknown) {
        (self.rotation, self.translation, self.logFocals, self.unknown) = (rotation, translation, logFocals, unknown)
    }

    private static func scaled(_ f: double3x3, _ focals: SIMD2<Double>) -> double3x3 {
        let left = SIMD3(focals.y, focals.y, 1)
        return double3x3(columns: (f.columns.0 * left * focals.x, f.columns.1 * left * focals.x, f.columns.2 * left))
    }
}

/// Any fundamental matrix, as U diag(1, sigma, 0) Vᵀ (COLMAP's `TinyFundamentalSampsonErrorCostFunctor`).
struct FactoredModel: EpipolarModel {
    var u: double3x3
    var v: double3x3
    var sigma: Double

    var parameterCount: Int { 7 }

    private var middle: double3x3 { double3x3(diagonal: SIMD3(1, sigma, 0)) }

    var matrix: double3x3 { u * middle * v.transpose }

    var derivatives: InlineArray<9, SIMD8<Double>> {
        let right = middle * v.transpose, left = u * middle
        return stacked(
            axes.map { u * crossMatrix($0) * right } + axes.map { left * crossMatrix(-$0) * v.transpose }
                + [u * double3x3(diagonal: SIMD3(0, 1, 0)) * v.transpose])
    }

    func moved(by delta: SIMD8<Double>) -> FactoredModel {
        FactoredModel(
            u: u * rotation(SIMD3(delta[0], delta[1], delta[2])), v: v * rotation(SIMD3(delta[3], delta[4], delta[5])),
            sigma: sigma + delta[6])
    }

    init(u: double3x3, v: double3x3, sigma: Double) { (self.u, self.v, self.sigma) = (u, v, sigma) }

    init?(fundamental f: double3x3) {
        guard let (u, s, v) = rankTwoFactors(f) else { return nil }
        self.init(u: u, v: v, sigma: s.y / s.x)
    }
}

/// Least squares on the Sampson error of `points` by Levenberg-Marquardt, with COLMAP's settings
/// (25 iterations, relative cost change 1e-6). No robust loss: the points are the current inliers.
func refined<Model: EpipolarModel>(_ start: Model, on points: [PointPair]) -> Model {
    /// Half the squared error, and with it JᵀJ (rows) and Jᵀr.
    func normalEquations(_ model: Model) -> (cost: Double, h: InlineArray<8, SIMD8<Double>>, g: SIMD8<Double>) {
        let f = model.matrix, d = model.derivatives
        var cost = 0.0, g = SIMD8<Double>.zero
        var h = InlineArray<8, SIMD8<Double>>(repeating: .zero)
        let count = model.parameterCount
        for p in points {
            let line2 = f.columns.0 * p.x + f.columns.1 * p.y + f.columns.2
            let h2 = SIMD3(p.z, p.w, 1)
            let l1x = simd_dot(f.columns.0, h2), l1y = simd_dot(f.columns.1, h2)
            let value = simd_dot(line2, h2)
            let gradient = line2.x * line2.x + line2.y * line2.y + l1x * l1x + l1y * l1y
            guard gradient > 0 else { continue }
            let w = 1 / gradient.squareRoot(), r = value * w, c = r * w * w
            // dr/dF = w x2 x1ᵀ - c (line2 x1ᵀ + x2 line1ᵀ), by columns.
            let line = SIMD3(line2.x, line2.y, 0) * c
            let c0 = h2 * (w * p.x - c * l1x) - line * p.x
            let c1 = h2 * (w * p.y - c * l1y) - line * p.y
            let c2 = h2 * w - line
            var j = d[0] * c0.x + d[1] * c0.y + d[2] * c0.z
            j += d[3] * c1.x + d[4] * c1.y + d[5] * c1.z
            j += d[6] * c2.x + d[7] * c2.y + d[8] * c2.z
            for k in 0..<count { h[k] += j * j[k] }
            g += j * r
            cost += 0.5 * r * r
        }
        return (cost, h, g)
    }
    func cost(_ model: Model) -> Double {
        let f = model.matrix
        return points.reduce(0) { $0 + 0.5 * squaredSampsonError(f, SIMD2($1.x, $1.y), SIMD2($1.z, $1.w)) }
    }

    var model = start
    var (current, h, g) = normalEquations(model)
    var damping = 1e-4, growth = 2.0
    for _ in 1..<25 {
        guard let step = solve(h, g, size: model.parameterCount, damping: damping) else {
            damping *= growth
            growth *= 2
            continue
        }
        let moved = model.moved(by: -step)
        let next = cost(moved)
        // How much of the reduction the linear model promised was found.
        var predicted = 0.0
        for k in 0..<model.parameterCount { predicted += step[k] * (2 * g[k] - (h[k] * step).sum()) }
        let ratio = 2 * (current - next) / predicted
        guard ratio > 0, next.isFinite else {
            damping *= growth
            growth *= 2
            if damping > 1e12 { break }
            continue
        }
        model = moved
        if current - next < 1e-6 * current { break }
        (current, h, g) = normalEquations(model)
        damping *= max(1.0 / 3, 1 - pow(2 * ratio - 1, 3))
        growth = 2
    }
    return model
}

/// Solves (H + damping · diag H) x = g by Cholesky; nil if the matrix is not positive definite.
private func solve(
    _ h: InlineArray<8, SIMD8<Double>>, _ g: SIMD8<Double>, size n: Int, damping: Double
) -> SIMD8<Double>? {
    var l = h, x = g
    for i in 0..<n {
        for j in 0...i {
            var sum = h[i][j]
            if i == j { sum += damping * max(h[i][i], 1e-12) }
            for k in 0..<j { sum -= l[i][k] * l[j][k] }
            if i == j {
                guard sum > 0 else { return nil }
                l[i][i] = sum.squareRoot()
            } else {
                l[i][j] = sum / l[j][j]
            }
        }
    }
    for i in 0..<n {
        for k in 0..<i { x[i] -= l[i][k] * x[k] }
        x[i] /= l[i][i]
    }
    for i in stride(from: n - 1, through: 0, by: -1) {
        for k in (i + 1)..<n { x[i] -= l[k][i] * x[k] }
        x[i] /= l[i][i]
    }
    return x
}

/// A homography x2 ~ H x1 by least squares on the normalized linear equations; nil if it is not
/// determined. COLMAP refits its homographies the same way, on raw pixels.
func fittedHomography(_ points: [PointPair]) -> double3x3? {
    guard points.count >= 4 else { return nil }
    let count = Double(points.count)
    let mean = points.reduce(.zero, +) / count
    let (a, b) = points.reduce(into: (0.0, 0.0)) { sums, p in
        let d = p - mean
        sums.0 += simd_length(SIMD2(d.x, d.y))
        sums.1 += simd_length(SIMD2(d.z, d.w))
    }
    guard a > 0, b > 0 else { return nil }
    let s1 = 2.0.squareRoot() * count / a, s2 = 2.0.squareRoot() * count / b
    // AᵀA of the rows (x1, 0, -u x1) and (0, x1, -v x1), in blocks of x1 x1ᵀ.
    var plain = double3x3(), byU = double3x3(), byV = double3x3(), bySquare = double3x3()
    for p in points {
        let d = p - mean
        let x = SIMD3(d.x * s1, d.y * s1, 1), u = d.z * s2, v = d.w * s2
        let outer = double3x3(columns: (x * x.x, x * x.y, x))
        plain += outer
        byU += outer * u
        byV += outer * v
        bySquare += outer * (u * u + v * v)
    }
    var normal = [Double](repeating: 0, count: 81)
    for i in 0..<3 {
        for j in 0..<3 {
            normal[i * 9 + j] = plain[i][j]
            normal[(i + 3) * 9 + j + 3] = plain[i][j]
            normal[i * 9 + j + 6] = -byU[i][j]
            normal[(i + 6) * 9 + j] = -byU[i][j]
            normal[(i + 3) * 9 + j + 6] = -byV[i][j]
            normal[(i + 6) * 9 + j + 3] = -byV[i][j]
            normal[(i + 6) * 9 + j + 6] = bySquare[i][j]
        }
    }
    let (values, vectors) = symmetricEigen(normal, size: 9)
    let order = values.indices.sorted { values[$0] < values[$1] }
    guard values[order[1]] > 1e-10 * values[order[8]] else { return nil }
    let h = vectors[order[0]]
    let normalized = double3x3(rows: [SIMD3(h[0], h[1], h[2]), SIMD3(h[3], h[4], h[5]), SIMD3(h[6], h[7], h[8])])
    let from1 = double3x3(columns: (SIMD3(s1, 0, 0), SIMD3(0, s1, 0), SIMD3(-s1 * mean.x, -s1 * mean.y, 1)))
    let to2 = double3x3(columns: (SIMD3(1 / s2, 0, 0), SIMD3(0, 1 / s2, 0), SIMD3(mean.z, mean.w, 1)))
    return to2 * normalized * from1
}

/// The squared distance in the second image between a point and the homography's image of its match.
func squaredTransferError(_ h: double3x3, _ p: PointPair) -> Double {
    let y = h.columns.0 * p.x + h.columns.1 * p.y + h.columns.2
    let dx = p.z - y.x / y.z, dy = p.w - y.y / y.z
    return dx * dx + dy * dy
}
