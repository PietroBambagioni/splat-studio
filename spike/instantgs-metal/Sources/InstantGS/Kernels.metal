// Training kernels for the InstantGS recipe (arXiv 2612.29510, https://github.com/jonggul2/InstantGS, Apache-2.0).
// The formulas follow its CUDA code. What differs is what Metal does not have: no threadgroup waits for another one,
// so binning is count, prefix sum, scatter and a sort per tile, as in msplat (Apache-2.0).
// The rasterizers follow the variants F and G of the raster lab of the branch exp/m3-fast-training: a thread owns 2x2 pixels.
#include <metal_stdlib>
using namespace metal;

constant uint TILE [[function_constant(0)]];   // Side of a tile in pixels: 8 or 16.
constant bool STATISTICS [[function_constant(1)]];  // Absolute gradients and the test on the transmittance, for density control.

// Weaker contributions are skipped: 1/256, except in the tests of the gradients, which do not see the edge this makes.
constant float MIN_ALPHA [[function_constant(2)]];

constant uint PROJECTED = 9;   // mean x y, conic a b c, opacity, color r g b (before the clamp at zero)
constant uint GRADIENTS = 12;  // mean x y, conic a b c, color r g b, opacity, absolute mean x y, seen through a clear path
constant uint MAX_TILE = 8192;
constant uint LOCAL_BITS = 13;
constant uint NONE = 0xffffffffu;
// The filter of the original 3DGS, which viewers expect, or that of Mip-Splatting, which takes opacity from small splats.
constant bool STANDARD [[function_constant(3)]];
constant float FILTER_VARIANCE = STANDARD ? 0.3f : 0.1f;
// Nearer splats are not drawn. Brush draws them from 0.01: what training does not see there becomes a haze over the photo.
constant float NEAR = STANDARD ? 0.01f : 0.2f;
constant float MAX_ALPHA = 255.0f / 256;
constant float STOP_TRANSMITTANCE = 1.0f / 8192;
constant float CLEAR_PATH = 0.9f;

struct View {
    float4 row0, row1, row2;  // world to camera, rotation and translation
    float4 centre;            // of the camera, in the world
    float fx, fy, cx, cy;     // in pixels; pixel i has its centre at coordinate i
    float limitX, limitY, padding0, padding1;
    float4 gain;              // of the photo: how much brighter it is than the splats, for each channel
};

struct Uniforms {
    uint count, views, width, height;
    uint tilesWide, tilesHigh, degree, step;
    float boxScale, dssim, l2, entropy;
    float scalePenalty, scaleRate, opacityRate, extra;
    float beta1, beta2, epsilon, inverseRoot2;  // inverseRoot2 = 1 / sqrt(1 - beta2^step)
    float rateMean, rateScale, rateRotation, rateOpacity;  // divided by 1 - beta1^step
    float rateBase, rateRest, padding0, padding1;
    float4 background;
};

struct Statistics { float gradient, absolute; uint views, seen; };

// MARK: Spherical harmonics

static inline void harmonics(float3 d, uint degree, thread float* y) {
    const float xx = d.x * d.x, yy = d.y * d.y, zz = d.z * d.z, xy = d.x * d.y, yz = d.y * d.z, xz = d.x * d.z;
    if (degree > 0) { y[0] = -0.4886025119029199f * d.y; y[1] = 0.4886025119029199f * d.z; y[2] = -0.4886025119029199f * d.x; }
    if (degree > 1) {
        y[3] = 1.0925484305920792f * xy; y[4] = -1.0925484305920792f * yz; y[5] = 0.31539156525252005f * (2 * zz - xx - yy);
        y[6] = -1.0925484305920792f * xz; y[7] = 0.5462742152960396f * (xx - yy);
    }
    if (degree > 2) {
        y[8] = -0.5900435899266435f * d.y * (3 * xx - yy); y[9] = 2.890611442640554f * xy * d.z;
        y[10] = -0.4570457994644658f * d.y * (4 * zz - xx - yy); y[11] = 0.3731763325901154f * d.z * (2 * zz - 3 * xx - 3 * yy);
        y[12] = -0.4570457994644658f * d.x * (4 * zz - xx - yy); y[13] = 1.445305721320277f * d.z * (xx - yy);
        y[14] = -0.5900435899266435f * d.x * (xx - 3 * yy);
    }
}

// Derivatives of the functions above by the direction, not yet projected on the sphere.
static inline float3 harmonicSlope(float3 d, uint k) {
    const float xx = d.x * d.x, yy = d.y * d.y, zz = d.z * d.z, xy = d.x * d.y, yz = d.y * d.z, xz = d.x * d.z;
    switch (k) {
    case 0: return -0.4886025119029199f * float3(0, 1, 0);
    case 1: return 0.4886025119029199f * float3(0, 0, 1);
    case 2: return -0.4886025119029199f * float3(1, 0, 0);
    case 3: return 1.0925484305920792f * float3(d.y, d.x, 0);
    case 4: return -1.0925484305920792f * float3(0, d.z, d.y);
    case 5: return 0.31539156525252005f * float3(-2 * d.x, -2 * d.y, 4 * d.z);
    case 6: return -1.0925484305920792f * float3(d.z, 0, d.x);
    case 7: return 0.5462742152960396f * float3(2 * d.x, -2 * d.y, 0);
    case 8: return -0.5900435899266435f * float3(6 * xy, 3 * (xx - yy), 0);
    case 9: return 2.890611442640554f * float3(yz, xz, xy);
    case 10: return -0.4570457994644658f * float3(-2 * xy, 4 * zz - xx - 3 * yy, 8 * yz);
    case 11: return 0.3731763325901154f * float3(-6 * xz, -6 * yz, 3 * (2 * zz - xx - yy));
    case 12: return -0.4570457994644658f * float3(4 * zz - 3 * xx - yy, -2 * xy, 8 * xz);
    case 13: return 1.445305721320277f * float3(2 * xz, -2 * yz, xx - yy);
    default: return -0.5900435899266435f * float3(3 * (xx - yy), -6 * xy, 0);
    }
}

// MARK: Geometry shared by the two directions

// Columns of the rotation of a unit quaternion stored as w x y z.
static inline float3x3 rotationMatrix(float4 q) {
    const float w = q.x, x = q.y, y = q.z, z = q.w;
    return float3x3(float3(1 - 2 * (y * y + z * z), 2 * (x * y + w * z), 2 * (x * z - w * y)),
                    float3(2 * (x * y - w * z), 1 - 2 * (x * x + z * z), 2 * (y * z + w * x)),
                    float3(2 * (x * z + w * y), 2 * (y * z - w * x), 1 - 2 * (x * x + y * y)));
}

struct Footprint {
    float3 camera;      // position in the camera
    float2 ratio;       // x/z and y/z
    float3 t0, t1;      // rows of the projection times the view rotation
    float3 u0, u1;      // the same along the scaled axes: covariance = [u0.u0 u0.u1; u0.u1 u1.u1]
    float3 covariance;  // without the filter
};

static inline Footprint footprint(float3 position, float3 scale, float3x3 rotation, constant View& view) {
    Footprint f;
    const float4 p = float4(position, 1);
    f.camera = float3(dot(view.row0, p), dot(view.row1, p), dot(view.row2, p));
    const float inverse = 1 / f.camera.z;
    f.ratio = f.camera.xy * inverse;
    const float2 r = clamp(f.ratio, -float2(view.limitX, view.limitY), float2(view.limitX, view.limitY));
    f.t0 = view.fx * inverse * (view.row0.xyz - r.x * view.row2.xyz);
    f.t1 = view.fy * inverse * (view.row1.xyz - r.y * view.row2.xyz);
    f.u0 = scale * (f.t0 * rotation);
    f.u1 = scale * (f.t1 * rotation);
    f.covariance = float3(dot(f.u0, f.u0), dot(f.u0, f.u1), dot(f.u1, f.u1));
    return f;
}

// The ellipse where the opacity falls to the threshold, and the tiles it touches row by row.
struct Ellipse {
    float2 mean;
    float a, b, c, level, determinant, extentX, extentY, rightAt;
    int firstRow, lastRow;
};

static inline Ellipse ellipse(float2 mean, float3 conic, float opacity, constant Uniforms& u) {
    Ellipse e;
    e.mean = mean; e.a = conic.x; e.b = conic.y; e.c = conic.z;
    e.level = u.boxScale * 2 * log(max(opacity / MIN_ALPHA, 1.0f));
    e.determinant = e.a * e.c - e.b * e.b;
    e.firstRow = 0; e.lastRow = -1;
    if (!(e.level > 0) || !(e.determinant > 0)) return e;
    e.extentX = sqrt(e.level * e.c / e.determinant);
    e.extentY = sqrt(e.level * e.a / e.determinant);
    e.rightAt = -e.b * e.extentX / e.c;
    const float low = ceil(mean.y - e.extentY), high = floor(mean.y + e.extentY);
    if (low > high || high < 0 || low > float(u.height - 1)) return e;
    e.firstRow = int(max(low, 0.0f)) / int(TILE);
    e.lastRow = int(min(high, float(u.height - 1))) / int(TILE);
    return e;
}

// First and last tile of a row; the last is before the first when the row has none.
static inline int2 tilesOfRow(thread const Ellipse& e, int row, constant Uniforms& u) {
    const float low = clamp(float(row * int(TILE)) - e.mean.y, -e.extentY, e.extentY);
    const float high = clamp(float(row * int(TILE) + int(TILE) - 1) - e.mean.y, -e.extentY, e.extentY);
    const float right = clamp(e.rightAt, low, high), left = clamp(-e.rightAt, low, high);
    const float rootRight = sqrt(max(0.0f, e.level * e.a - e.determinant * right * right));
    const float rootLeft = sqrt(max(0.0f, e.level * e.a - e.determinant * left * left));
    const float first = ceil(e.mean.x + (-e.b * left - rootLeft) / e.a), last = floor(e.mean.x + (-e.b * right + rootRight) / e.a);
    if (first > last || last < 0 || first > float(u.width - 1)) return int2(0, -1);
    return int2(int(max(first, 0.0f)) / int(TILE), int(min(last, float(u.width - 1))) / int(TILE));
}

static inline float sigmoid(float x) { return 1 / (1 + exp(-x)); }

// MARK: Projection and binning

// One thread per splat and view. The splats in view are packed in `projected`; `slots` says where each one went.
kernel void project(device const packed_float3* positions [[buffer(0)]], device const packed_float3* scales [[buffer(1)]],
                    device const packed_float4* rotations [[buffer(2)]], device const float* opacities [[buffer(3)]],
                    device const packed_float3* base [[buffer(4)]], device const packed_float3* rest [[buffer(5)]],
                    constant View* views [[buffer(6)]], constant Uniforms& u [[buffer(7)]],
                    device float* projected [[buffer(8)]], device float2* depths [[buffer(9)]], device uint* slots [[buffer(10)]],
                    device atomic_uint* counters [[buffer(11)]], device atomic_uint* tileCounts [[buffer(12)]],
                    device packed_float3* covariances [[buffer(13)]],
                    uint2 id [[thread_position_in_grid]]) {
    const uint index = id.x, viewIndex = id.y;
    constant View& view = views[viewIndex];
    const float4 p = float4(float3(positions[index]), 1);
    bool visible = dot(view.row2, p) > NEAR;
    Footprint f;
    float2 mean = 0;
    float3 conic = 0;
    float opacity = 0;
    Ellipse e;
    if (visible) {
        const float4 q = rotations[index];
        f = footprint(p.xyz, exp(float3(scales[index])), rotationMatrix(q / max(length(q), 1e-12f)), view);
        mean = float2(view.fx, view.fy) * f.ratio + float2(view.cx, view.cy);
        const float a = f.covariance.x + FILTER_VARIANCE, b = f.covariance.y, c = f.covariance.z + FILTER_VARIANCE;
        const float inverse = 1 / (a * c - b * b);
        conic = float3(c, -b, a) * inverse;
        // The filter makes the splat wider, and this keeps its mass.
        const float bare = max(1e-6f, f.covariance.x * f.covariance.z - b * b);
        opacity = min(sigmoid(opacities[index]) * (STANDARD ? 1.0f : sqrt(bare * inverse)), MAX_ALPHA);
        e = ellipse(mean, conic, opacity, u);
        visible = false;
        for (int row = e.firstRow; row <= e.lastRow && !visible; row++) {
            const int2 span = tilesOfRow(e, row, u);
            visible = span.y >= span.x;
        }
    }
    const uint before = simd_prefix_exclusive_sum(uint(visible)), total = simd_sum(uint(visible));
    uint start = 0;
    if (simd_is_first() && total > 0) {
        start = atomic_fetch_add_explicit(&counters[0], total, memory_order_relaxed);
        atomic_fetch_add_explicit(&counters[8 + viewIndex], total, memory_order_relaxed);
    }
    const uint slot = simd_broadcast_first(start) + before;
    slots[viewIndex * u.count + index] = visible ? slot : NONE;
    if (!visible) return;

    float3 color = 0.28209479177387814f * float3(base[index]) + 0.5f;
    if (u.degree > 0) {
        float y[15];
        harmonics(normalize(p.xyz - view.centre.xyz), u.degree, y);
        const uint terms = (u.degree + 1) * (u.degree + 1) - 1;
        for (uint k = 0; k < terms; k++) color += y[k] * float3(rest[index * 15 + k]);
    }
    device float* out = projected + slot * PROJECTED;
    out[0] = mean.x; out[1] = mean.y; out[2] = conic.x; out[3] = conic.y; out[4] = conic.z; out[5] = opacity;
    out[6] = color.r; out[7] = color.g; out[8] = color.b;
    depths[slot] = float2(f.camera.z, as_type<float>(viewIndex));
    if (STATISTICS) covariances[slot] = f.covariance + float3(FILTER_VARIANCE, 0, FILTER_VARIANCE);
    const uint tileBase = viewIndex * u.tilesWide * u.tilesHigh;
    for (int row = e.firstRow; row <= e.lastRow; row++) {
        const int2 span = tilesOfRow(e, row, u);
        for (int x = span.x; x <= span.y; x++)
            atomic_fetch_add_explicit(&tileCounts[tileBase + uint(row) * u.tilesWide + uint(x)], 1u, memory_order_relaxed);
    }
}

// Start of each tile's list, in one threadgroup. Also the indirect arguments of the kernels that visit the splats in view.
kernel void offsets(device uint* tileCounts [[buffer(0)]], device uint* tileStarts [[buffer(1)]],
                    device uint* counters [[buffer(2)]], constant uint& tiles [[buffer(3)]], constant uint& capacity [[buffer(4)]],
                    threadgroup uint* sums [[threadgroup(0)]],
                    uint worker [[thread_index_in_threadgroup]], uint threads [[threads_per_threadgroup]]) {
    const uint share = (tiles + threads - 1) / threads, first = min(worker * share, tiles), last = min(first + share, tiles);
    uint sum = 0, longest = 0, dropped = 0;
    for (uint i = first; i < last; i++) {
        sum += tileCounts[i];
        longest = max(longest, tileCounts[i]);
        dropped += tileCounts[i] > MAX_TILE ? tileCounts[i] - MAX_TILE : 0;
    }
    sums[worker] = sum;
    sums[threads + worker] = longest;
    sums[2 * threads + worker] = dropped;
    threadgroup_barrier(mem_flags::mem_threadgroup);
    if (worker == 0) {
        uint running = 0, top = 0, lost = 0;
        for (uint i = 0; i < threads; i++) {
            const uint value = sums[i];
            sums[i] = running;
            running += value;
            top = max(top, sums[threads + i]);
            lost += sums[2 * threads + i];
        }
        const bool fits = running <= capacity;
        counters[1] = running; counters[2] = top; counters[3] = lost;
        counters[4] = fits ? (counters[0] + 63) / 64 : 0; counters[5] = 1; counters[6] = 1;
        counters[7] = fits ? 0 : 1;
    }
    threadgroup_barrier(mem_flags::mem_threadgroup | mem_flags::mem_device);
    uint running = sums[worker];
    for (uint i = first; i < last; i++) {
        tileStarts[i] = running;
        running += tileCounts[i];
        if (counters[7] != 0) tileCounts[i] = 0;  // Nothing is scattered, so nothing may be read.
    }
}

kernel void scatter(device const float* projected [[buffer(0)]], device const float2* depths [[buffer(1)]],
                    device const uint* tileStarts [[buffer(2)]], device atomic_uint* cursors [[buffer(3)]],
                    device uint2* pairs [[buffer(4)]], device const uint* counters [[buffer(5)]], constant Uniforms& u [[buffer(6)]],
                    uint slot [[thread_position_in_grid]]) {
    if (slot >= counters[0]) return;
    device const float* in = projected + slot * PROJECTED;
    const Ellipse e = ellipse(float2(in[0], in[1]), float3(in[2], in[3], in[4]), in[5], u);
    const uint tileBase = as_type<uint>(depths[slot].y) * u.tilesWide * u.tilesHigh;
    const uint2 pair = uint2(slot, as_type<uint>(depths[slot].x));
    for (int row = e.firstRow; row <= e.lastRow; row++) {
        const int2 span = tilesOfRow(e, row, u);
        for (int x = span.x; x <= span.y; x++) {
            const uint tile = tileBase + uint(row) * u.tilesWide + uint(x);
            pairs[tileStarts[tile] + atomic_fetch_add_explicit(&cursors[tile], 1u, memory_order_relaxed)] = pair;
        }
    }
}

// Sorts one tile's list by depth. The key holds the depth, spread over the range of the tile, and the place in the list:
// 19 bits of the logarithm of the depth are a step of about 1e-5 of the depth.
kernel void sortTile(device const uint* tileCounts [[buffer(0)]], device const uint* tileStarts [[buffer(1)]],
                     device const uint2* pairs [[buffer(2)]], device uint* sorted [[buffer(3)]],
                     threadgroup uint* keys [[threadgroup(0)]],
                     uint tile [[threadgroup_position_in_grid]], uint worker [[thread_index_in_threadgroup]],
                     uint threads [[threads_per_threadgroup]], uint group [[simdgroup_index_in_threadgroup]],
                     uint groups [[simdgroups_per_threadgroup]]) {
    const uint count = min(tileCounts[tile], MAX_TILE), start = tileStarts[tile];
    if (count == 0) return;
    float low = INFINITY, high = 0;
    for (uint i = worker; i < count; i += threads) {
        const float z = as_type<float>(pairs[start + i].y);
        low = min(low, z);
        high = max(high, z);
    }
    keys[2 * group] = as_type<uint>(simd_min(low));
    keys[2 * group + 1] = as_type<uint>(simd_max(high));
    threadgroup_barrier(mem_flags::mem_threadgroup);
    for (uint i = 0; i < groups; i++) {
        low = min(low, as_type<float>(keys[2 * i]));
        high = max(high, as_type<float>(keys[2 * i + 1]));
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);
    uint size = 1;
    while (size < count) size <<= 1;
    const float origin = log(low), spread = float((1u << (32 - LOCAL_BITS)) - 1) / max(log(high) - origin, 1e-6f);
    for (uint i = worker; i < size; i += threads)
        keys[i] = i < count
            ? (min(uint((log(as_type<float>(pairs[start + i].y)) - origin) * spread), (1u << (32 - LOCAL_BITS)) - 2) << LOCAL_BITS) | i
            : NONE;
    threadgroup_barrier(mem_flags::mem_threadgroup);
    for (uint span = 2; span <= size; span <<= 1) {
        // The first pass of each merge compares mirrored places, so every pass sorts upwards.
        for (uint i = worker; i < size / 2; i += threads) {
            const uint block = i / (span / 2) * span, offset = i % (span / 2);
            const uint a = block + offset, b = block + span - 1 - offset;
            const uint x = keys[a], y = keys[b];
            if (x > y) { keys[a] = y; keys[b] = x; }
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);
        for (uint gap = span / 4; gap > 0; gap >>= 1) {
            for (uint i = worker; i < size / 2; i += threads) {
                const uint a = i / gap * 2 * gap + i % gap, b = a + gap;
                const uint x = keys[a], y = keys[b];
                if (x > y) { keys[a] = y; keys[b] = x; }
            }
            threadgroup_barrier(mem_flags::mem_threadgroup);
        }
    }
    for (uint i = worker; i < count; i += threads) sorted[start + i] = pairs[start + (keys[i] & (MAX_TILE - 1))].x;
}

// MARK: Rasterizers

static inline uint2 quadInTile(uint i) {
    uint x = i & 0x55, y = (i >> 1) & 0x55;
    x = (x | (x >> 1)) & 0x33; y = (y | (y >> 1)) & 0x33;
    x = (x | (x >> 2)) & 0x0f; y = (y | (y >> 2)) & 0x0f;
    return 2 * uint2(x, y);
}

static inline float addUp(float4 v) { return v.x + v.y + v.z + v.w; }

struct Quad {
    uint2 origin;
    uint image;   // first pixel of the view
    uint tile;
    bool4 inside;
};

static inline Quad pixelQuad(uint3 group, uint worker, constant Uniforms& u) {
    Quad q;
    q.origin = group.xy * TILE + quadInTile(worker);
    q.image = group.z * u.width * u.height;
    q.tile = group.z * u.tilesWide * u.tilesHigh + group.y * u.tilesWide + group.x;
    const bool x0 = q.origin.x < u.width && q.origin.y < u.height, x1 = q.origin.x + 1 < u.width, y1 = q.origin.y + 1 < u.height;
    q.inside = bool4(x0, x0 && x1, x0 && y1, x0 && x1 && y1);
    return q;
}

// Color of each pixel, with its transmittance in the last component, and how much of each tile's list was of use.
kernel void rasterize(device const uint* sorted [[buffer(0)]], device const uint* tileCounts [[buffer(1)]],
                      device const uint* tileStarts [[buffer(2)]], device const float* projected [[buffer(3)]],
                      device float4* image [[buffer(4)]], device atomic_uint* useful [[buffer(5)]], constant Uniforms& u [[buffer(6)]],
                      uint3 group [[threadgroup_position_in_grid]], uint worker [[thread_index_in_threadgroup]]) {
    const Quad q = pixelQuad(group, worker, u);
    const float2 corner = float2(q.origin);
    const float4 ox = float4(0, 1, 0, 1), oy = float4(0, 0, 1, 1);
    float4 t = select(float4(0), float4(1), q.inside), r = 0, g = 0, b = 0;
    const uint start = tileStarts[q.tile], count = min(tileCounts[q.tile], MAX_TILE);
    uint mine = 0;
    for (uint i = 0; i < count; i++) {
        if ((i & 15) == 15 && !simd_any(any(t >= STOP_TRANSMITTANCE))) break;
        device const float* p = projected + sorted[start + i] * PROJECTED;
        const float2 d = float2(p[0], p[1]) - corner;
        const float4 dx = d.x - ox, dy = d.y - oy;
        const float4 power = p[2] * dx * dx + 2 * p[3] * dx * dy + p[4] * dy * dy;
        const float4 alpha = p[5] * exp2(-0.72134752f * power);
        const bool4 active = t >= STOP_TRANSMITTANCE && alpha >= MIN_ALPHA;
        if (!simd_any(any(active))) continue;
        const float4 weight = select(float4(0), alpha * t, active);
        r += weight * max(p[6], 0.0f); g += weight * max(p[7], 0.0f); b += weight * max(p[8], 0.0f);
        t -= weight;
        mine = i + 1;
    }
    const uint pixel = q.image + q.origin.y * u.width + q.origin.x;
    for (uint k = 0; k < 4; k++)
        if (q.inside[k])
            image[pixel + (k & 1) + (k >> 1) * u.width] = float4(float3(r[k], g[k], b[k]) + t[k] * u.background.rgb, t[k]);
    const uint most = simd_max(mine);
    if (simd_is_first()) atomic_fetch_max_explicit(&useful[q.tile], most, memory_order_relaxed);
}

// Replays the forward pass from the front. `owed` is minus what the splats still to come give to the loss.
kernel void rasterizeBackward(device const uint* sorted [[buffer(0)]], device const uint* useful [[buffer(1)]],
                              device const uint* tileStarts [[buffer(2)]], device const float* projected [[buffer(3)]],
                              device const float4* image [[buffer(4)]], device const packed_float3* loss [[buffer(5)]],
                              constant Uniforms& u [[buffer(6)]], device atomic_float* gradients [[buffer(7)]],
                              uint3 group [[threadgroup_position_in_grid]], uint worker [[thread_index_in_threadgroup]],
                              uint lane [[thread_index_in_simdgroup]]) {
    const Quad q = pixelQuad(group, worker, u);
    const float2 corner = float2(q.origin);
    const float4 ox = float4(0, 1, 0, 1), oy = float4(0, 0, 1, 1);
    float4 vr = 0, vg = 0, vb = 0, owed = 0;
    const uint pixel = q.image + q.origin.y * u.width + q.origin.x;
    for (uint k = 0; k < 4; k++) {
        if (!q.inside[k]) continue;
        const uint at = pixel + (k & 1) + (k >> 1) * u.width;
        const float3 v = loss[at];
        vr[k] = v.r; vg[k] = v.g; vb[k] = v.b;
        owed[k] = -dot(image[at].rgb, v);
    }
    float4 t = select(float4(0), float4(1), q.inside);
    const uint start = tileStarts[q.tile], count = useful[q.tile];
    for (uint i = 0; i < count; i++) {
        const uint slot = sorted[start + i];
        device const float* p = projected + slot * PROJECTED;
        const float2 d = float2(p[0], p[1]) - corner;
        const float4 dx = d.x - ox, dy = d.y - oy;
        const float4 gx = p[2] * dx + p[3] * dy, gy = p[3] * dx + p[4] * dy;
        const float4 alpha = p[5] * exp2(-0.72134752f * (gx * dx + gy * dy));
        const bool4 active = t >= STOP_TRANSMITTANCE && alpha >= MIN_ALPHA;
        if (!simd_any(any(active))) continue;
        const float4 weight = select(float4(0), alpha * t, active);
        const float4 paid = max(p[6], 0.0f) * vr + max(p[7], 0.0f) * vg + max(p[8], 0.0f) * vb;
        // Derivative by the power of the exponential, times two.
        const float4 vs = select(float4(0), alpha * (t * paid + owed) / (alpha - 1), active);
        const float4 wx = vs * dx, wy = vs * dy;
        const float4 first = simd_sum(float4(dot(weight, vr), dot(weight, vg), dot(weight, vb), addUp(vs)));
        const float4 second = simd_sum(float4(addUp(wx), addUp(wy), dot(wx, dx), dot(wx, dy)));
        const float third = simd_sum(dot(wy, dy));
        float3 extra = 0;
        if (STATISTICS) {
            extra.xy = simd_sum(float2(addUp(abs(vs * gx)), addUp(abs(vs * gy))));
            extra.z = simd_any(any(active && t > CLEAR_PATH)) ? 1 : 0;
        }
        owed += weight * paid;
        t -= weight;
        // One lane for each component, a different one for each splat: one atomic instruction for all of them.
        const uint part = (lane + i) & 15;
        if (lane < 16 && part < (STATISTICS ? GRADIENTS : 9)) {
            const float value = part == 0 ? p[2] * second.x + p[3] * second.y : part == 1 ? p[3] * second.x + p[4] * second.y
                : part == 2 ? 0.5f * second.z : part == 3 ? second.w : part == 4 ? 0.5f * third
                : part == 5 ? (p[6] >= 0 ? first.x : 0) : part == 6 ? (p[7] >= 0 ? first.y : 0) : part == 7 ? (p[8] >= 0 ? first.z : 0)
                : part == 8 ? -first.w / p[5] : part == 9 ? extra.x : part == 10 ? extra.y : extra.z;
            atomic_fetch_add_explicit(gradients + slot * GRADIENTS + part, value, memory_order_relaxed);
        }
    }
}

// MARK: Loss

constant float C1 = 0.0001f, C2 = 0.0009f;
constant float TAPS[3] = {0.307801329123f, 0.384397341753f, 0.307801329123f};  // Gaussian with sigma 1.5, 3 taps

static inline float3 targetColor(uchar4 pixel) { return float3(pixel.rgb) / 255; }

// Derivatives of SSIM by the statistics of the 3x3 window around each pixel, divided by two except the variance's.
kernel void windowDerivatives(device const float4* image [[buffer(0)]], device const uchar4* targets [[buffer(1)]],
                              constant uint* targetStarts [[buffer(2)]], constant Uniforms& u [[buffer(3)]],
                              device packed_float3* derivatives [[buffer(4)]], constant View* views [[buffer(6)]], uint3 id [[thread_position_in_grid]]) {
    const uint pixels = u.width * u.height;
    device const float4* x = image + id.z * pixels;
    device const uchar4* y = targets + targetStarts[id.z];
    float3 meanX = 0, meanY = 0, xx = 0, yy = 0, xy = 0;
    for (int dy = -1; dy <= 1; dy++) for (int dx = -1; dx <= 1; dx++) {
        const int2 at = int2(id.xy) + int2(dx, dy);
        if (any(at < 0) || at.x >= int(u.width) || at.y >= int(u.height)) continue;
        const uint pixel = uint(at.y) * u.width + uint(at.x);
        const float w = TAPS[dx + 1] * TAPS[dy + 1];
        const float3 a = x[pixel].rgb * views[id.z].gain.rgb, b = targetColor(y[pixel]);
        meanX += w * a; meanY += w * b; xx += w * a * a; yy += w * b * b; xy += w * a * b;
    }
    const float3 varianceX = xx - meanX * meanX, varianceY = yy - meanY * meanY, covariance = xy - meanX * meanY;
    const float3 a = meanX * meanX + meanY * meanY + C1, b = varianceX + varianceY + C2;
    const float3 c = 2 * meanX * meanY + C1, d = 2 * covariance + C2;
    const float3 inverse = 1 / (a * b), ratio = c * d * inverse * inverse;
    device packed_float3* out = derivatives + 3 * (id.z * pixels + id.y * u.width + id.x);
    out[0] = meanY * (d - c) * inverse - meanX * ratio * (b - a);
    out[1] = -ratio * a;
    out[2] = c * inverse;
}

// Gradient of (1 - w) L1 + w (1 - SSIM) + l2 MSE. Every view has its own mean, and the views add up.
kernel void lossGradient(device const float4* image [[buffer(0)]], device const uchar4* targets [[buffer(1)]],
                         constant uint* targetStarts [[buffer(2)]], constant Uniforms& u [[buffer(3)]],
                         device const packed_float3* derivatives [[buffer(4)]], device packed_float3* gradient [[buffer(5)]],
                         constant View* views [[buffer(6)]], uint3 id [[thread_position_in_grid]]) {
    const uint pixels = u.width * u.height, first = id.z * pixels, here = id.y * u.width + id.x;
    float3 mean = 0, variance = 0, covariance = 0;
    for (int dy = -1; dy <= 1; dy++) for (int dx = -1; dx <= 1; dx++) {
        const int2 at = int2(id.xy) + int2(dx, dy);
        if (any(at < 0) || at.x >= int(u.width) || at.y >= int(u.height)) continue;
        const uint pixel = 3 * (first + uint(at.y) * u.width + uint(at.x));
        const float w = TAPS[dx + 1] * TAPS[dy + 1];
        mean += w * float3(derivatives[pixel]); variance += w * float3(derivatives[pixel + 1]); covariance += w * float3(derivatives[pixel + 2]);
    }
    const float3 gain = views[id.z].gain.rgb, x = image[first + here].rgb * gain, y = targetColor(targets[targetStarts[id.z] + here]), difference = x - y;
    const float scale = 1 / float(3 * pixels);
    gradient[first + here] = scale * gain * ((1 - u.dssim) * sign(difference) - 2 * u.dssim * (mean + x * variance + y * covariance)
                                      + 2 * u.l2 * difference);
}

// MARK: Back to three dimensions, and the optimizer

static inline float3 adam(device packed_float3& first, device packed_float3& second, float3 gradient, float rate,
                          constant Uniforms& u, thread float3& inverse) {
    const float3 m = u.beta1 * float3(first) + (1 - u.beta1) * gradient;
    const float3 v = u.beta2 * float3(second) + (1 - u.beta2) * gradient * gradient;
    first = m; second = v;
    inverse = 1 / (sqrt(v) * u.inverseRoot2 + u.epsilon);
    return rate * m * inverse;
}

// Colors share the second moment between the channels: the mean of the three squares.
static inline float3 adamColor(device packed_float3& first, device float& second, float3 gradient, float rate, constant Uniforms& u) {
    const float3 m = u.beta1 * float3(first) + (1 - u.beta1) * gradient;
    const float v = u.beta2 * second + (1 - u.beta2) / 3 * dot(gradient, gradient);
    first = m; second = v;
    return rate * m / (sqrt(v) * u.inverseRoot2 + u.epsilon);
}

kernel void step(device packed_float3* positions [[buffer(0)]], device packed_float3* scales [[buffer(1)]],
                 device packed_float4* rotations [[buffer(2)]], device float* opacities [[buffer(3)]],
                 device packed_float3* base [[buffer(4)]], device packed_float3* rest [[buffer(5)]],
                 device packed_float3* positionM [[buffer(6)]], device packed_float3* positionV [[buffer(7)]],
                 device packed_float3* scaleM [[buffer(8)]], device packed_float3* scaleV [[buffer(9)]],
                 device packed_float4* rotationM [[buffer(10)]], device packed_float4* rotationV [[buffer(11)]],
                 device float* opacityM [[buffer(12)]], device float* opacityV [[buffer(13)]],
                 device packed_float3* baseM [[buffer(14)]], device float* baseV [[buffer(15)]],
                 device packed_float3* restM [[buffer(16)]], device float* restV [[buffer(17)]],
                 device const uint* slots [[buffer(18)]], device const float* gradients [[buffer(19)]],
                 constant View* views [[buffer(20)]], constant Uniforms& u [[buffer(21)]],
                 device const uint* counters [[buffer(22)]], device Statistics* statistics [[buffer(23)]],
                 device const float* projected [[buffer(24)]],
                 uint index [[thread_position_in_grid]]) {
    if (counters[7] != 0) return;  // The lists of this step did not fit: leave the model as it is.
    uint seen = 0;
    bool moves = false;
    for (uint v = 0; v < u.views; v++) {
        const uint slot = slots[v * u.count + index];
        if (slot == NONE) continue;
        seen |= 1u << v;
        device const float* g = gradients + slot * GRADIENTS;
        for (uint k = 0; k < 9; k++) moves = moves || g[k] != 0;
    }
    if (seen == 0) return;
    const float logit = opacities[index], opacity = sigmoid(logit);
    float entropy = 0;
    if (u.entropy > 0 && opacity > 1e-6f && opacity < 1 - 1e-6f) {
        for (uint v = 0; v < u.views; v++) if (seen & (1u << v)) entropy += 1 / float(max(counters[8 + v], 1u));
        entropy *= u.entropy * opacity * (1 - opacity) * -logit;
    }
    const float3 position = positions[index], logScale = scales[index], scale = exp(logScale);
    const float4 raw = rotations[index];
    const float size = max(length(raw), 1e-12f);
    const float4 q = raw / size;
    const float3x3 r = rotationMatrix(q);

    float3 gPosition = 0, gScale = 0;
    float3x3 gAxes = float3x3(0);  // by the columns of the rotation times the scales
    float gOpacity = 0;
    float3 gBase = 0, gRest[15];
    const uint terms = (u.degree + 1) * (u.degree + 1) - 1;
    for (uint k = 0; k < terms; k++) gRest[k] = 0;
    Statistics s;
    if (STATISTICS) s = statistics[index];
    for (uint v = 0; v < u.views; v++) {
        if (!(seen & (1u << v))) continue;
        constant View& view = views[v];
        const uint slot = slots[v * u.count + index];
        device const float* g = gradients + slot * GRADIENTS;
        if (STATISTICS) {
            const float2 half_ = 0.5f * float2(u.width, u.height);
            s.gradient += length(float2(g[0], g[1]) * half_);
            s.absolute += length(float2(g[9], g[10]) * half_);
            s.views += 1;
        }
        if (!moves) continue;
        const Footprint f = footprint(position, scale, r, view);
        device const float* p = projected + slot * PROJECTED;
        const float a = p[2], b = p[3], c = p[4];
        // By the covariance, through its inverse.
        const float dxx = -(a * a * g[2] + a * b * g[3] + b * b * g[4]);
        const float dyy = -(b * b * g[2] + b * c * g[3] + c * c * g[4]);
        const float dxy = -(2 * a * b * g[2] + (a * c + b * b) * g[3] + 2 * b * c * g[4]);
        const float3 du0 = 2 * dxx * f.u0 + dxy * f.u1, du1 = 2 * dyy * f.u1 + dxy * f.u0;
        gScale += f.u0 * du0 + f.u1 * du1;
        for (uint k = 0; k < 3; k++) gAxes[k] += f.t0 * du0[k] + f.t1 * du1[k];
        const float inverse = 1 / f.camera.z;
        const float3 depthAxis = scale * (view.row2.xyz * r);
        const bool freeX = abs(f.ratio.x) <= view.limitX, freeY = abs(f.ratio.y) <= view.limitY;
        float3 d;
        d.x = view.fx * inverse * (g[0] - (freeX ? inverse * dot(depthAxis, du0) : 0));
        d.y = view.fy * inverse * (g[1] - (freeY ? inverse * dot(depthAxis, du1) : 0));
        d.z = -2 * inverse * dot(f.covariance, float3(dxx, dxy, dyy)) - dot(f.ratio, d.xy);
        gPosition += d.x * view.row0.xyz + d.y * view.row1.xyz + d.z * view.row2.xyz;
        gOpacity += g[8] * p[5] * (1 - opacity);  // The factor of the filter cancels out in the logarithm.
        const float3 color = float3(g[5], g[6], g[7]);
        gBase += 0.28209479177387814f * color;
        if (u.degree > 0) {
            const float3 away = position - view.centre.xyz;
            const float distance = length(away);
            const float3 direction = away / distance;
            float y[15];
            harmonics(direction, u.degree, y);
            float3 slope = 0;
            for (uint k = 0; k < terms; k++) {
                gRest[k] += y[k] * color;
                slope += harmonicSlope(direction, k) * dot(float3(rest[index * 15 + k]), color);
            }
            gPosition += (slope - direction * dot(direction, slope)) / distance;
        }
    }
    if (STATISTICS) {
        s.seen |= 1;
        statistics[index] = s;
    }

    if (moves) {
        float3 inverse;
        positions[index] = position - adam(positionM[index], positionV[index], gPosition, u.rateMean, u, inverse);
        float3 next = logScale - adam(scaleM[index], scaleV[index], gScale, u.rateScale, u, inverse);
        if (u.scalePenalty > 0) next -= u.scaleRate * clamp(u.scalePenalty * scale * inverse, -10.0f, 10.0f);
        scales[index] = next;

        const float3 g0 = gAxes[0] * scale.x, g1 = gAxes[1] * scale.y, g2 = gAxes[2] * scale.z;  // by the columns of the rotation
        const float w = q.x, x = q.y, y = q.z, z = q.w;
        float4 gQ = 2 * float4(-z * g1.x + y * g2.x + z * g0.y - x * g2.y - y * g0.z + x * g1.z,
                               y * g1.x + z * g2.x + y * g0.y - 2 * x * g1.y - w * g2.y + z * g0.z + w * g1.z - 2 * x * g2.z,
                               -2 * y * g0.x + x * g1.x + w * g2.x + x * g0.y + z * g2.y - w * g0.z + z * g1.z - 2 * y * g2.z,
                               -2 * z * g0.x - w * g1.x + x * g2.x + w * g0.y - 2 * z * g1.y + y * g2.y + x * g0.z + y * g1.z);
        gQ = (gQ - q * dot(gQ, q)) / size;
        const float4 m = u.beta1 * float4(rotationM[index]) + (1 - u.beta1) * gQ;
        const float4 v = u.beta2 * float4(rotationV[index]) + (1 - u.beta2) * gQ * gQ;
        rotationM[index] = m; rotationV[index] = v;
        rotations[index] = raw - u.rateRotation * m / (sqrt(v) * u.inverseRoot2 + u.epsilon);

        base[index] = float3(base[index]) - adamColor(baseM[index], baseV[index], gBase, u.rateBase, u);
        for (uint k = 0; k < terms; k++) {
            const uint at = index * 15 + k;
            rest[at] = float3(rest[at]) - adamColor(restM[at], restV[at], gRest[k], u.rateRest, u);
        }
    }
    if (moves || entropy != 0) {
        const float m = u.beta1 * opacityM[index] + (1 - u.beta1) * gOpacity;
        const float v = u.beta2 * opacityV[index] + (1 - u.beta2) * gOpacity * gOpacity;
        opacityM[index] = m; opacityV[index] = v;
        const float inverse = 1 / (sqrt(v) * u.inverseRoot2 + u.epsilon);
        opacities[index] = logit - u.rateOpacity * m * inverse - u.opacityRate * clamp(entropy * inverse, -10.0f, 10.0f);
    }
}

// Average of the opacities and scales over the last steps, which becomes the model at the end.
kernel void average(device const float* opacities [[buffer(0)]], device const packed_float3* scales [[buffer(1)]],
                    device packed_float4* averages [[buffer(2)]], constant float& keep [[buffer(3)]],
                    uint index [[thread_position_in_grid]]) {
    averages[index] = mix(float4(scales[index], opacities[index]), float4(averages[index]), keep);
}

// MARK: Detail statistics

struct DetailCounts { ushort views, high, low, splitX, splitY, splitZ; };
struct ProbeCount { ushort seen, high; };

static inline uint pcg(uint x) {
    const uint state = x * 747796405u + 2891336453u, word = ((state >> ((state >> 28) + 4)) ^ state) * 277803737u;
    return (word >> 22) ^ word;
}

struct Taps { uint pixel[4]; float weight[4]; };

static inline Taps bilinear(float2 at, constant Uniforms& u) {
    Taps taps;
    const float2 corner = floor(at), part = at - corner;
    for (uint k = 0; k < 4; k++) {
        const int2 p = int2(corner) + int2(k & 1, k >> 1);
        const bool inside = all(p >= 0) && p.x < int(u.width) && p.y < int(u.height);
        taps.pixel[k] = inside ? uint(p.y) * u.width + uint(p.x) : 0;
        taps.weight[k] = inside ? ((k & 1) ? part.x : 1 - part.x) * ((k >> 1) ? part.y : 1 - part.y) : 0;
    }
    return taps;
}

// Squared length on the image of each axis of a splat centred at `ratio` and `depth`.
static inline float3 axisLengths(float3x3 axes, float2 ratio, float depth, constant View& view) {
    const float2 r = clamp(ratio, -float2(view.limitX, view.limitY), float2(view.limitX, view.limitY));
    float3 lengths;
    for (uint j = 0; j < 3; j++) {
        const float2 on = float2(view.fx, view.fy) / depth * (axes[j].xy - r * axes[j].z);
        lengths[j] = dot(on, on) + 1e-8f;
    }
    return lengths;
}

// Compares each splat with the finest detail of the photos where it falls, and finds which of its 27 parts still have error.
kernel void detail(device const packed_float3* positions [[buffer(0)]], device const packed_float3* scales [[buffer(1)]],
                   device const packed_float4* rotations [[buffer(2)]], device const float* opacities [[buffer(3)]],
                   device const uint* slots [[buffer(4)]], device const float* gradients [[buffer(5)]],
                   device const float* projected [[buffer(6)]], device const packed_float3* covariances [[buffer(7)]],
                   device const float* frequency [[buffer(8)]], constant uint* frequencyStarts [[buffer(9)]],
                   device const packed_float3* loss [[buffer(10)]],
                   constant View* views [[buffer(11)]], constant Uniforms& u [[buffer(12)]], device const uint* counters [[buffer(13)]],
                   device DetailCounts* details [[buffer(14)]], device ProbeCount* probes [[buffer(15)]], device float* probeLoss [[buffer(16)]],
                   uint index [[thread_position_in_grid]]) {
    if (counters[7] != 0 || !(sigmoid(opacities[index]) > 0.4f)) return;
    const float4 raw = rotations[index];
    const float3x3 r = rotationMatrix(raw / max(length(raw), 1e-12f));
    const float3 scale = exp(float3(scales[index]));
    DetailCounts counts = details[index];
    const uint pixels = u.width * u.height;
    for (uint v = 0; v < u.views; v++) {
        const uint slot = slots[v * u.count + index];
        if (slot == NONE) continue;
        device const float* g = gradients + slot * GRADIENTS;
        if (g[11] == 0 || !(length(float2(g[0] * u.width, g[1] * u.height)) * 0.5f > 2e-5f)) continue;
        constant View& view = views[v];
        device const float* map = frequency + frequencyStarts[v];
        const float4 p = float4(float3(positions[index]), 1);
        const float3 camera = float3(dot(view.row0, p), dot(view.row1, p), dot(view.row2, p));
        const float2 mean = float2(projected[slot * PROJECTED], projected[slot * PROJECTED + 1]);
        float3x3 axes;  // of the splat, in the camera, times the scales
        for (uint j = 0; j < 3; j++) axes[j] = scale[j] * float3(dot(view.row0.xyz, r[j]), dot(view.row1.xyz, r[j]), dot(view.row2.xyz, r[j]));

        // The detail at a random point of the splat.
        const float3 cov = covariances[slot];
        const uint seed = pcg(pcg(u.step * 8 + v) ^ index);
        const float u1 = 1 - float(seed >> 8) / 16777216, u2 = float(pcg(seed ^ 0x9e3779b9u) >> 8) / 16777216;
        const float2 normal = sqrt(-2 * log(u1)) * float2(cos(6.2831853f * u2), sin(6.2831853f * u2));
        const float l11 = sqrt(max(cov.x, 1e-6f)), l21 = cov.y / l11, l22 = sqrt(max(cov.z - l21 * l21, 1e-6f));
        Taps taps = bilinear(mean + float2(l11 * normal.x, l21 * normal.x + l22 * normal.y), u);
        float finest = 1e-5f;
        for (uint k = 0; k < 4; k++) finest += taps.weight[k] * map[taps.pixel[k]];
        const float3 eta = sqrt(axisLengths(axes, camera.xy / camera.z, camera.z, view)) * finest;
        const ushort3 parts = ushort3(min(ceil(sqrt(max(eta, 1.0f))), 65535.0f));
        counts.views += 1;
        counts.splitX = max(counts.splitX, parts.x); counts.splitY = max(counts.splitY, parts.y); counts.splitZ = max(counts.splitZ, parts.z);
        const float most = max3(eta.x, eta.y, eta.z);
        if (most > 0.75f) counts.high += 1; else if (most <= 0.1f) counts.low += 1;

        for (uint part = 0; part < 27; part++) {
            const float3 cell = float3(int3(part / 9, part / 3 % 3, part % 3) - 1);
            const float3 at = camera + axes[0] * cell.x + axes[1] * cell.y + axes[2] * cell.z;
            if (!(at.z > NEAR)) continue;
            const float2 on = float2(view.fx, view.fy) * at.xy / at.z + float2(view.cx, view.cy);
            if (any(on < 0) || on.x >= u.width || on.y >= u.height) continue;
            taps = bilinear(on, u);
            float wave = 1e-5f, error = 0;
            for (uint k = 0; k < 4; k++) {
                wave += taps.weight[k] * map[taps.pixel[k]];
                error += taps.weight[k] * dot(abs(float3(loss[v * pixels + taps.pixel[k]])), float3(1));
            }
            const float3 lengths = axisLengths(axes, at.xy / at.z, at.z, view);
            device ProbeCount& probe = probes[index * 27 + part];
            probe.seen += 1;
            if (sqrt(max3(lengths.x, lengths.y, lengths.z)) * wave > 0.75f) probe.high += 1;
            probeLoss[index * 27 + part] += error * pixels / 3;
        }
    }
    details[index] = counts;
}

kernel void clear(device uint* words [[buffer(0)]], constant uint& value [[buffer(1)]], uint index [[thread_position_in_grid]]) {
    words[index] = value;
}

// The gradients of the splats in view only: the buffer has room for all of them.
kernel void clearGradients(device float* gradients [[buffer(0)]], device const uint* counters [[buffer(1)]],
                           uint slot [[thread_position_in_grid]]) {
    if (slot >= counters[0]) return;
    for (uint k = 0; k < GRADIENTS; k++) gradients[slot * GRADIENTS + k] = 0;
}
