/// Metal kernels of `SIFTExtractor`: the parts of VLFeat's `sift.c` (0.9.21, as COLMAP 4.2.1 bundles
/// it) that run per pixel or per keypoint. Ported after kryuchenko/colmap-metal (COLMAP's license).
///
/// VLFeat: Copyright (C) 2007-11, Andrea Vedaldi and Brian Fulkerson; Copyright (C) 2012-13, The
/// VLFeat Team; BSD-2-Clause. COLMAP: Copyright (c), ETH Zurich and UNC Chapel Hill; BSD-3-Clause.
enum SIFTKernels {
    static let source = """
        #include <metal_stdlib>
        using namespace metal;

        struct Size { int width, height; };

        // Grey as COLMAP's Bitmap::CloneAsGrey rounds it, in integers, 0-255.
        static float greyLevel(device const uchar4* image, int index) {
            const uint3 c = uint3(image[index].rgb);
            return float((2126 * c.r + 7152 * c.g + 722 * c.b + 5000) / 10000);
        }
        static float grey(device const uchar4* image, int index) { return greyLevel(image, index) / 255.0f; }

        // The image at a smaller size, as COLMAP's Bitmap::Thumbnail makes it: grey first, then
        // OpenImageIO's resize with a triangle filter one output pixel in radius, back to 8 bits. From
        // 3840 to 3200 px many sums fall halfway between two levels, so the operations are the ones of
        // OpenImageIO's build on arm64, fused multiply-adds included.
        struct Reduction { int width, height, toWidth, toHeight; };
        kernel void reduce(constant Reduction& r [[buffer(0)]],
                           device const uchar4* image [[buffer(1)]],
                           device uchar4* out [[buffer(2)]],
                           uint2 g [[thread_position_in_grid]]) {
            const float2 from = float2(r.width, r.height), to = float2(r.toWidth, r.toHeight);
            const float2 ratio = to / from;
            const float2 source = (float2(g) + 0.5f) * (1.0f / to) * from;
            const float2 pixel = floor(source), offset = source - pixel - 0.5f;
            const int2 radius = int2(ceil(1.0f / ratio));
            float2 total = 0;
            for (int k = -max(radius.x, radius.y); k <= max(radius.x, radius.y); ++k)
                total += max(1.0f - abs(ratio * (float(k) - offset)), 0.0f);
            float sum = 0;
            for (int j = -radius.y; j <= radius.y; ++j) {
                const float wy = max(1.0f - abs(ratio.y * (float(j) - offset.y)), 0.0f) / total.y;
                const int row = clamp(int(pixel.y) + j, 0, r.height - 1) * r.width;
                for (int i = -radius.x; i <= radius.x; ++i) {
                    const float wx = max(1.0f - abs(ratio.x * (float(i) - offset.x)), 0.0f) / total.x;
                    const float value = greyLevel(image, row + clamp(int(pixel.x) + i, 0, r.width - 1)) * (1.0f / 255.0f);
                    sum = fma(wy * wx, value, sum);
                }
            }
            out[g.y * r.toWidth + g.x] = uchar4(uchar3(uchar(clamp(fma(sum, 255.0f, 0.5f), 0.0f, 255.0f))), 255);
        }

        // The image at twice its size: even samples are pixels, odd ones the mean of their neighbours.
        kernel void upsample(constant Size& in [[buffer(0)]],
                             device const uchar4* image [[buffer(1)]],
                             device float* out [[buffer(2)]],
                             uint2 g [[thread_position_in_grid]]) {
            const int x0 = g.x / 2, x1 = min(x0 + int(g.x & 1), in.width - 1);
            const int y0 = g.y / 2, y1 = min(y0 + int(g.y & 1), in.height - 1);
            const float top = 0.5f * (grey(image, y0 * in.width + x0) + grey(image, y0 * in.width + x1));
            const float bottom = 0.5f * (grey(image, y1 * in.width + x0) + grey(image, y1 * in.width + x1));
            out[g.y * 2 * in.width + g.x] = 0.5f * (top + bottom);
        }

        // Every second pixel of every second row.
        kernel void downsample(constant Size& in [[buffer(0)]],
                               device const float* image [[buffer(1)]],
                               device float* out [[buffer(2)]],
                               uint2 g [[thread_position_in_grid]]) {
            out[g.y * (in.width / 2) + g.x] = image[2 * g.y * in.width + 2 * g.x];
        }

        // One pass of a separable filter of 2 * radius + 1 taps, borders padded by continuity.
        struct Filter { int width, height, radius, vertical; };
        kernel void convolve(constant Filter& f [[buffer(0)]],
                             device const float* in [[buffer(1)]],
                             device float* out [[buffer(2)]],
                             constant float* taps [[buffer(3)]],
                             uint2 g [[thread_position_in_grid]]) {
            const int x = g.x, y = g.y;
            float sum = 0;
            if (f.vertical) {
                for (int k = -f.radius; k <= f.radius; ++k)
                    sum += taps[k + f.radius] * in[clamp(y + k, 0, f.height - 1) * f.width + x];
            } else {
                for (int k = -f.radius; k <= f.radius; ++k)
                    sum += taps[k + f.radius] * in[y * f.width + clamp(x + k, 0, f.width - 1)];
            }
            out[y * f.width + x] = sum;
        }

        // Extrema of a difference of Gaussians over their 26 neighbours. `gaussians` points at the
        // first of the four consecutive levels whose differences are the ones below, at and above.
        struct Search { int width, height; uint level, capacity; float threshold; };
        struct Extremum { ushort x, y; uint level; };
        kernel void findExtrema(constant Search& s [[buffer(0)]],
                                device const float* gaussians [[buffer(1)]],
                                device atomic_uint* count [[buffer(2)]],
                                device Extremum* out [[buffer(3)]],
                                uint2 g [[thread_position_in_grid]]) {
            const int size = s.width * s.height;
            device const float* a = gaussians + (g.y + 1) * s.width + g.x + 1;
            device const float* b = a + size;
            device const float* c = b + size;
            device const float* d = c + size;
            const float value = *c - *b;
            if (!(abs(value) >= s.threshold)) return;
            const float sign = value > 0 ? 1 : -1;
            for (int dy = -1; dy <= 1; ++dy) {
                for (int dx = -1; dx <= 1; ++dx) {
                    const int j = dy * s.width + dx;
                    if (!(sign * value > sign * (b[j] - a[j])) || !(sign * value > sign * (d[j] - c[j]))) return;
                    if (j != 0 && !(sign * value > sign * (c[j] - b[j]))) return;
                }
            }
            const uint index = atomic_fetch_add_explicit(count, 1, memory_order_relaxed);
            if (index < s.capacity) out[index] = { ushort(g.x + 1), ushort(g.y + 1), s.level };
        }

        constant float twoPi = 2 * M_PI_F;

        static float mod2Pi(float x) {
            while (x > twoPi) x -= twoPi;
            while (x < 0) x += twoPi;
            return x;
        }

        // VLFeat's approximation, off by up to 0.01 rad: descriptors depend on it.
        static float fastAtan2(float y, float x) {
            const float ay = abs(y) + 1.19209290e-07f;
            const float r = x >= 0 ? (x - ay) / (x + ay) : (x + ay) / (ay - x);
            const float angle = (x >= 0 ? M_PI_F / 4 : 3 * M_PI_F / 4) + (0.1821f * r * r - 0.9675f) * r;
            return y < 0 ? -angle : angle;
        }

        // A keypoint in the pixels of its octave, and the Gaussian level it is described on.
        struct Keypoint { float x, y, sigma, angle; uint offset; int width, height; };

        // Magnitude and angle of the gradient; one-sided differences at the borders.
        static float2 gradient(device const float* image, constant Keypoint& k, int x, int y) {
            device const float* p = image + y * k.width + x;
            const float gx = x == 0 ? p[1] - p[0] : x == k.width - 1 ? p[0] - p[-1] : 0.5f * (p[1] - p[-1]);
            const float gy = y == 0 ? p[k.width] - p[0]
                : y == k.height - 1 ? p[0] - p[-k.width] : 0.5f * (p[k.width] - p[-k.width]);
            return float2(sqrt(gx * gx + gy * gy), mod2Pi(fastAtan2(gy, gx) + twoPi));
        }

        // vl_sift_calc_keypoint_orientations, cut at the two orientations COLMAP uses: the first two
        // peaks of the histogram above 80% of its maximum. -1 stands for none.
        kernel void orient(device const float* pyramid [[buffer(0)]],
                           constant Keypoint* keypoints [[buffer(1)]],
                           device float2* out [[buffer(2)]],
                           uint id [[thread_position_in_grid]]) {
            constexpr int bins = 36;
            constant Keypoint& k = keypoints[id];
            device const float* image = pyramid + k.offset;
            float2 angles = -1;
            const int xi = int(k.x + 0.5f), yi = int(k.y + 0.5f);
            if (xi > k.width - 1 || yi > k.height - 1) { out[id] = angles; return; }
            const float sigma = 1.5f * k.sigma;
            const int radius = max(int(floor(3 * sigma)), 1);
            float histogram[bins] = {0};
            for (int y = max(yi - radius, 0); y <= min(yi + radius, k.height - 1); ++y) {
                for (int x = max(xi - radius, 0); x <= min(xi + radius, k.width - 1); ++x) {
                    const float dx = x - k.x, dy = y - k.y;
                    const float r2 = dx * dx + dy * dy;
                    if (r2 >= radius * radius + 0.6f) continue;
                    const float2 g = gradient(image, k, x, y);
                    const float weight = exp(-r2 / (2 * sigma * sigma)) * g.x;
                    const float position = bins * g.y / twoPi;
                    const int bin = int(floor(position - 0.5f));
                    const float share = position - bin - 0.5f;
                    histogram[(bin + bins) % bins] += (1 - share) * weight;
                    histogram[(bin + 1) % bins] += share * weight;
                }
            }
            for (int pass = 0; pass < 6; ++pass) {
                float previous = histogram[bins - 1];
                const float first = histogram[0];
                for (int i = 0; i < bins - 1; ++i) {
                    const float smoothed = (previous + histogram[i] + histogram[i + 1]) / 3;
                    previous = histogram[i];
                    histogram[i] = smoothed;
                }
                histogram[bins - 1] = (previous + histogram[bins - 1] + first) / 3;
            }
            float highest = 0;
            for (int i = 0; i < bins; ++i) highest = max(highest, histogram[i]);
            int found = 0;
            for (int i = 0; i < bins && found < 2; ++i) {
                const float h = histogram[i], before = histogram[(i + bins - 1) % bins], after = histogram[(i + 1) % bins];
                if (h > 0.8f * highest && h > before && h > after) {
                    const float offset = -0.5f * (after - before) / (after + before - 2 * h);
                    angles[found++] = twoPi * (i + offset + 0.5f) / bins;
                }
            }
            out[id] = angles;
        }

        static float normalize(thread float* values) {
            float sum = 0;
            for (int i = 0; i < 128; ++i) sum += values[i] * values[i];
            const float norm = sqrt(sum) + 1.19209290e-07f;
            for (int i = 0; i < 128; ++i) values[i] /= norm;
            return norm;
        }

        // vl_sift_calc_keypoint_descriptor, then COLMAP's RootSIFT: L1 normalization, square root,
        // norm 512 in uint8, orientation bins in the order of Lowe's SIFT.
        kernel void describe(device const float* pyramid [[buffer(0)]],
                             constant Keypoint* keypoints [[buffer(1)]],
                             device uchar* out [[buffer(2)]],
                             uint id [[thread_position_in_grid]]) {
            constant Keypoint& k = keypoints[id];
            device const float* image = pyramid + k.offset;
            float d[128] = {0};
            const int xi = int(k.x + 0.5f), yi = int(k.y + 0.5f);
            if (xi < k.width && yi < k.height - 1) {
                const float s = sin(k.angle), c = cos(k.angle);
                const float binSize = 3 * k.sigma;
                const int radius = int(floor(M_SQRT2_F * binSize * 5 / 2 + 0.5f));
                for (int y = max(yi - radius, 1); y <= min(yi + radius, k.height - 2); ++y) {
                    for (int x = max(xi - radius, 1); x <= min(xi + radius, k.width - 2); ++x) {
                        const float dx = x - k.x, dy = y - k.y;
                        const float nx = (c * dx + s * dy) / binSize, ny = (-s * dx + c * dy) / binSize;
                        const int bx = int(floor(nx - 0.5f)), by = int(floor(ny - 0.5f));
                        if (bx < -3 || bx > 1 || by < -3 || by > 1) continue;
                        const float2 g = gradient(image, k, x, y);
                        const float nt = 8 * mod2Pi(g.y - k.angle) / twoPi;
                        const int bt = int(floor(nt));
                        const float rx = nx - (bx + 0.5f), ry = ny - (by + 0.5f), rt = nt - bt;
                        const float weight = exp(-(nx * nx + ny * ny) / 8) * g.x;
                        for (int i = 0; i < 2; ++i) {
                            for (int j = 0; j < 2; ++j) {
                                const int column = bx + i + 2, row = by + j + 2;
                                if (column < 0 || column > 3 || row < 0 || row > 3) continue;
                                const float w = weight * abs(1 - i - rx) * abs(1 - j - ry);
                                const int base = row * 32 + column * 8;
                                d[base + bt % 8] += w * (1 - rt);
                                d[base + (bt + 1) % 8] += w * rt;
                            }
                        }
                    }
                }
            }
            normalize(d);
            for (int i = 0; i < 128; ++i) d[i] = min(d[i], 0.2f);
            normalize(d);
            float total = 0;
            for (int i = 0; i < 128; ++i) total += d[i];
            for (int i = 0; i < 128; ++i) {
                const float value = total > 0 ? round(512 * sqrt(d[i] / total)) : 0;
                out[id * 128 + (i & ~7) + ((8 - (i & 7)) & 7)] = uchar(min(value, 255.0f));
            }
        }
        """
}
