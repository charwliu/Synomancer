/**
 * @file EBookSVGFilters.swift
 * @brief 实现 SVG 滤镜图元链与 CSS 滤镜函数的解析、执行计划生成以及离屏光栅化求值。
 */

import PublicationCore
import EBookStyles
import Accelerate
import CoreGraphics
#if !EBOOK_HB_ONLY
import CoreText
#else
import CoreGraphics
#endif
import Foundation
import simd

/**
 * @brief 负责解析并执行 SVG `<filter>` 定义与 CSS `filter` 函数链。
 *
 * 滤镜链在元素自身的局部坐标系下求值，执行顺序早于该元素的裁剪、遮罩与不透明度。
 */
final class EBookSVGFilters {
    /// @brief 章节 DOM 元素类型别名。
    typealias Element = EBookChapter.Element

    /**
     * @brief SVG `filterUnits` 与 `primitiveUnits` 支持的坐标单位空间。
     */
    private enum Units: String {
        /// @brief 使用元素所在的用户坐标系（`userSpaceOnUse`）。
        case userSpaceOnUse
        /// @brief 使用目标元素对象包围盒的归一化比例坐标（`objectBoundingBox`）。
        case objectBoundingBox
    }

    /**
     * @brief 滤镜图元的输入源引用。
     */
    fileprivate enum Input {
        /// @brief 原始绘制图像（`SourceGraphic`）。
        case graphic
        /// @brief 仅保留原始图像 Alpha 通道的黑色剪影（`SourceAlpha`）。
        case alpha
        /// @brief 前序指定索引滤镜步骤的输出结果。
        case result(Int)
    }

    /**
     * @brief `feImage` 图元解析得到的外部或片段图像引用描述。
     */
    struct ImageReference {
        /// @brief `href` 属性指向的原始目标地址。
        let href: String
        /// @brief 发起该引用的 SVG 文档作用域。
        let origin: EBookSVGResources.Scope
        /// @brief 可选的 `preserveAspectRatio` 纵横比对齐配置。
        let aspectRatio: String?
    }

    /**
     * @brief `feImage` 图元加载完成后可直接绘制的图像载体。
     */
    enum ImageArtwork {
        /// @brief 外部位图或图像资源及其绘制矩形。
        case resource(EBookReference, CGRect)
        /// @brief 内联 SVG 元素片段展开后的矢量图层列表与文本排布器。
        case fragment([EBookFixedPage.Layer], NativeFramesetter?)

        /**
         * @brief 将当前 `feImage` 载体绘制到指定的离屏位图上下文中。
         *
         * @param context 目标 Core Graphics 上下文。
         * @param scale 当前光栅网格相对逻辑坐标的缩放倍率。
         * @param budget 内部嵌套遮罩允许使用的最大像素预算。
         * @param drawImage 绘制图像资源的回调闭包。
         */
        func draw(in context: CGContext, scale: CGFloat, budget: Int, drawImage: EBookFixedPage.DrawImage?) {
            switch self {
            case let .resource(reference, frame):
                drawImage?(reference, frame, context, max(frame.width, frame.height) * scale, true, .auto)
            case let .fragment(layers, setter):
                #if !EBOOK_HB_ONLY
                let drawText: EBookFixedPage.DrawText? = setter.map { setter in
                    { _, range, rect, mode, canvas in
                        EBookFixedPage.drawTextFrame(range, in: rect, mode: mode, using: setter, context: canvas)
                    }
                }
                #else
                let drawText: EBookFixedPage.DrawText? = nil
                #endif
                EBookFixedPage.drawLayers(layers, in: context, scale: scale, maskPixels: budget,
                                          drawText: drawText, drawImage: drawImage)
            }
        }
    }

    /// @brief 加载 `feImage` 引用内容的回调类型（参数依次为图像引用、目标框、视口尺寸与坐标变换）。
    typealias LoadImage = (ImageReference, CGRect, CGSize, CGAffineTransform) throws -> ImageArtwork?

    /**
     * @brief 单个滤镜步骤对应的具体像素运算操作。
     */
    fileprivate enum Operation {
        /// @brief 原样透传输入图像（用于退化或无效卷积回退）。
        case passthrough
        /// @brief CSS `blur()` 使用的全画布盒式近似模糊。
        case blur(CGSize)
        /// @brief SVG `feGaussianBlur` 高斯模糊（支持边缘采样模式）。
        case gaussianBlur(CGSize, RasterEdge)
        /// @brief SVG `feConvolveMatrix` 空间卷积矩阵滤波。
        case convolution(Convolution)
        /// @brief SVG `feDiffuseLighting` / `feSpecularLighting` 光照着色。
        case lighting(Lighting)
        /// @brief SVG `feMorphology` 形态学膨胀（`dilate`）或腐蚀（`erode`）。
        case morphology(radius: CGSize, dilates: Bool)
        /// @brief SVG `feDisplacementMap` 基于通道的像素置换映射。
        case displacement(scale: CGSize, horizontal: Channel, vertical: Channel)
        /// @brief SVG `feOffset` 像素平移偏移。
        case offset(CGSize)
        /// @brief SVG `feFlood` 纯色填充。
        case flood(CGColor)
        /// @brief SVG `feImage` 图像导入。
        case image(ImageReference?)
        /// @brief SVG `feTurbulence` Perlin 湍流或分形噪声纹理生成。
        case turbulence(Noise)
        /// @brief SVG `feTile` 区域平铺。
        case tile
        /// @brief SVG `feComposite`（Porter-Duff 模式）与 `feBlend` 混合。
        case composite(CGBlendMode)
        /// @brief SVG `feComposite` 的 `arithmetic` 算术合成系数 `(k1, k2, k3, k4)`。
        case arithmetic(SIMD4<Float>)
        /// @brief SVG `feColorMatrix` 或等效 CSS 色彩矩阵变换（含偏移向量）。
        case colorMatrix(simd_float4x4, bias: SIMD4<Float>)
        /// @brief SVG `feComponentTransfer` 四通道（R/G/B/A）分量传递函数。
        case transfer([Transfer])
        /// @brief SVG `feMerge` 多输入图层叠加合并。
        case merge
        /// @brief SVG `feDropShadow` 或 CSS `drop-shadow()` 投影效果。
        case shadow(offset: CGSize, deviation: CGSize, color: CGColor)

        /// @brief 估算该操作在每个像素上的相对计算开销权重，用于动态缩放离屏光栅像素预算。
        var pixelWork: Int {
            switch self {
            case .turbulence(let noise): return max(1, noise.octaves)
            case .gaussianBlur: return 8
            case .convolution(let kernel): return max(1, kernel.taps.count * (kernel.spacing == nil ? 1 : 4))
            case .lighting(let light): return light.spacing == nil ? 12 : 36
            case .image: return 2
            default: return 1
            }
        }
    }

    /**
     * @brief 光栅滤波在采样越界时使用的边缘扩展模式（对应 `edgeMode`）。
     */
    fileprivate enum RasterEdge: String {
        /// @brief 复制最近的边界像素值（`duplicate`）。
        case duplicate
        /// @brief 周期性环绕回另一侧边界（`wrap`）。
        case wrap
        /// @brief 越界像素视为全透明黑（`none`）。
        case none
    }

    /**
     * @brief SVG `feConvolveMatrix` 卷积核参数及非零抽头表。
     */
    fileprivate struct Convolution {
        /**
         * @brief 卷积核中的单个非零权重抽头。
         */
        struct Tap {
            /// @brief 抽头在反转卷积核中的列索引。
            let column: Int
            /// @brief 抽头在反转卷积核中的行索引。
            let row: Int
            /// @brief 除以 `divisor` 后的归一化权重。
            let weight: Float
        }

        /**
         * @brief 一维像素坐标经边缘处理后的双线性插值采样索引。
         */
        struct Sample {
            /// @brief 下界整数像素索引；越界且模式为 `.none` 时为 `-1`。
            let lower: Int
            /// @brief 上界整数像素索引；越界且模式为 `.none` 时为 `-1`。
            let upper: Int
            /// @brief 在 `lower` 与 `upper` 之间的插值小数权重（0..<1）。
            let fraction: Float

            /**
             * @brief 按给定范围与边缘模式构造一维采样位置。
             *
             * @param position 目标连续采样坐标。
             * @param range 有效像素索引范围。
             * @param edge 越界时的边缘扩展策略。
             */
            init(_ position: CGFloat, within range: Range<Int>, edge: RasterEdge) {
                let start = CGFloat(range.lowerBound)
                let end = CGFloat(range.upperBound)
                let local: CGFloat
                switch edge {
                case .duplicate:
                    local = min(end - 1, max(start, position))
                case .wrap:
                    let offset = (position - start).truncatingRemainder(dividingBy: end - start)
                    let wrapped = offset < 0 ? offset + (end - start) : offset
                    local = min(end.nextDown, start + wrapped)
                case .none:
                    local = min(end, max(start - 1, position))
                }
                let index = Int(floor(local))
                let next = index + 1
                lower = range.contains(index) ? index : (edge == .wrap ? range.lowerBound : -1)
                upper = range.contains(next) ? next : (edge == .wrap ? range.lowerBound : -1)
                fraction = Float(local - CGFloat(index))
            }
        }

        /// @brief 卷积核列数（宽度）。
        let columns: Int
        /// @brief 卷积核行数（高度）。
        let rows: Int
        /// @brief 卷积核锚点所在列索引（`targetX`）。
        let targetX: Int
        /// @brief 卷积核锚点所在行索引（`targetY`）。
        let targetY: Int
        /// @brief 经行列翻转及归一化后的非零权重抽头列表。
        let taps: [Tap]
        /// @brief 卷积累加后附加的常量偏置值（`bias`）。
        let bias: Float
        /// @brief 采样越界时的边缘模式（`edgeMode`）。
        let edge: RasterEdge
        /// @brief 是否仅对 RGB 执行卷积并保留原始 Alpha（`preserveAlpha`）。
        let preserveAlpha: Bool
        /// @brief 可选的自定义卷积步长（`kernelUnitLength`）。
        var spacing: CGSize?
    }

    /**
     * @brief SVG `feDiffuseLighting` 与 `feSpecularLighting` 光照模型参数。
     */
    fileprivate struct Lighting {
        /**
         * @brief 光照滤镜支持的三类光源定义。
         */
        enum Source {
            /// @brief 无限远平行光源，保存单位方向向量（`feDistantLight`）。
            case distant(SIMD3<Double>)
            /// @brief 点光源，保存三维空间坐标（`fePointLight`）。
            case point(SIMD3<Double>)
            /// @brief 聚光灯，保存光源位置、主轴单位向量、聚光指数与余弦截止阈值（`feSpotLight`）。
            case spot(position: SIMD3<Double>, axis: SIMD3<Double>, exponent: Double, cutoff: Double)

            /**
             * @brief 计算表面指定三维点处入射光线的单位方向与衰减强度。
             *
             * @param position 表面采样点在三维高度场中的坐标。
             * @return 入射光单位方向向量及光强衰减系数。
             */
            func ray(at position: SIMD3<Double>) -> (direction: SIMD3<Double>, strength: Double) {
                switch self {
                case .distant(let direction):
                    return (direction, 1)
                case .point(let light):
                    return (Lighting.normalized(light - position), 1)
                case let .spot(light, axis, exponent, cutoff):
                    let direction = Lighting.normalized(light - position)
                    let alignment = min(1, simd_dot(-direction, axis))
                    let strength = alignment > 0 && alignment >= cutoff ? pow(alignment, exponent) : 0
                    return (direction, strength)
                }
            }
        }

        /// @brief 光源几何与方向配置。
        let source: Source
        /// @brief 光照颜色（`lighting-color`）。
        let color: CGColor
        /// @brief 将 Alpha 映射为表面高度的比例因子（`surfaceScale`）。
        let surfaceScale: Double
        /// @brief 漫反射系数（`diffuseConstant`）或镜面反射系数（`specularConstant`）。
        let constant: Double
        /// @brief 镜面高光指数（`specularExponent`）；漫反射光照时为 `nil`。
        let specularExponent: Double?
        /// @brief 可选的法线差分采样步长（`kernelUnitLength`）。
        let spacing: CGSize?
        /// @brief 当 `primitiveUnits` 为 `objectBoundingBox` 时记录的目标对象包围盒。
        var objectBounds: CGRect?

        /**
         * @brief 将三维双精度向量归一化为单位向量；零向量或非有限值时返回 `.zero`。
         *
         * @param vector 待归一化的三维向量。
         * @return 归一化后的单位向量或 `.zero`。
         */
        static func normalized(_ vector: SIMD3<Double>) -> SIMD3<Double> {
            let length = simd_length(vector)
            return length > 0 && length.isFinite ? vector / length : .zero
        }
    }

    /**
     * @brief SVG `feTurbulence` 规范兼容的 Perlin 噪声与分形湍流生成器。
     */
    fileprivate struct Noise {
        /**
         * @brief 单个坐标轴在某一倍频程上的晶格索引与平滑插值因子。
         */
        struct AxisSample {
            /// @brief 下界晶格索引。
            let lower: Int
            /// @brief 上界晶格索引。
            let upper: Int
            /// @brief 晶格内相对小数位置（0..<1）。
            let fraction: Float

            /// @brief 经三次 Hermite 缓动曲线（$3t^2 - 2t^3$）计算得到的平滑插值权重。
            var blend: Float { fraction * fraction * (3 - 2 * fraction) }
        }

        /// @brief 噪声排列表与梯度表的固定晶格尺寸（256）。
        private static let latticeSize = 256
        /// @brief SVG 规范定义的 Park-Miller 线性同余随机数模数（$2^{31} - 1$）。
        private static let randomModulus = Int64(2_147_483_647)
        /// @brief 基于种子生成的 256 项随机排列表。
        private let permutation: [Int]
        /// @brief 每个晶格索引对应的 RGBA 四通道二维单位梯度向量。
        private let gradients: [(x: SIMD4<Float>, y: SIMD4<Float>)]
        /// @brief 叠加的噪声倍频程数量（上限截断至 12）。
        let octaves: Int
        /// @brief 为 `true` 时生成 `fractalNoise`，为 `false` 时生成绝对值叠加的 `turbulence`。
        let fractal: Bool
        /// @brief 是否启用平铺无缝拼接模式（`stitchTiles="stitch"`）。
        let stitches: Bool
        /// @brief 基础空间频率（水平与垂直方向）。
        var frequency: CGSize
        /// @brief 噪声采样坐标原点（`objectBoundingBox` 模式下对齐对象包围盒原点）。
        var origin = CGPoint.zero

        /**
         * @brief 按 SVG 规范的伪随机序列初始化噪声排列表与四通道梯度向量表。
         *
         * @param frequency 水平与垂直基础频率。
         * @param seed 伪随机数种子。
         * @param octaves 噪声倍频程数量。
         * @param fractal 是否采用 `fractalNoise` 模式。
         * @param stitches 是否启用瓦片边缘无缝拼接。
         */
        init(frequency: CGSize, seed: Int64, octaves: Int, fractal: Bool, stitches: Bool) {
            self.frequency = frequency
            // Beyond 12 octaves the remaining amplitude is below one step of the raster's 8-bit channels.
            self.octaves = min(12, octaves)
            self.fractal = fractal
            self.stitches = stitches
            let upper = Self.randomModulus - 1
            var state = seed <= 0 ? 1 - (seed % upper) : min(seed, upper)
            func nextRandom() -> Int64 {
                state = (state * 16_807) % Self.randomModulus
                return state
            }
            let range = Int64(2 * Self.latticeSize)
            var vectors = [(x: SIMD4<Float>, y: SIMD4<Float>)](
                repeating: (.zero, .zero), count: Self.latticeSize
            )
            // The sequence advances through all red gradients, then green, blue and alpha.
            for channel in 0..<4 {
                for index in vectors.indices {
                    var direction: SIMD2<Float>
                    var squaredLength: Float
                    repeat {
                        let x = Float(nextRandom() % range) / Float(Self.latticeSize) - 1
                        let y = Float(nextRandom() % range) / Float(Self.latticeSize) - 1
                        direction = SIMD2(x, y)
                        squaredLength = simd_length_squared(direction)
                    } while squaredLength <= 0 || squaredLength > 1
                    direction /= sqrt(squaredLength)
                    vectors[index].x[channel] = direction.x
                    vectors[index].y[channel] = direction.y
                }
            }
            var order = Array(vectors.indices)
            for index in order.indices.reversed() where index > 0 {
                order.swapAt(index, Int(nextRandom() % Int64(Self.latticeSize)))
            }
            permutation = order
            gradients = vectors
        }

        /**
         * @brief 预先计算单个坐标轴上各倍频程的晶格采样表。
         *
         * @param count 当前轴需要采样的像素总数。
         * @param first 首个采样像素在噪声坐标系中的位置。
         * @param spacing 相邻采样像素在噪声坐标系中的步长。
         * @param start 拼接瓦片区域起点。
         * @param size 拼接瓦片区域长度。
         * @param frequency 当前轴的基础噪声频率。
         * @return 按倍频程索引组织的一维采样数组表。
         */
        func samples(count: Int, first: CGFloat, spacing: CGFloat, start: CGFloat, size: CGFloat,
                     frequency: CGFloat) -> [[AxisSample]] {
            let cycles = frequency * size
            let lowCycles = floor(cycles)
            let highCycles = ceil(cycles)
            let period: CGFloat
            if stitches, cycles.isFinite, cycles > 0, size > 0 {
                period = lowCycles > 0 && cycles / lowCycles < highCycles / cycles ? lowCycles : highCycles
            } else {
                period = 0
            }
            let base = period > 0 ? period / size : frequency
            return (0..<octaves).map { octave in
                let multiplier = CGFloat(1 << octave)
                let density = base * multiplier
                let repeatLength = period * multiplier
                let endOfTile = floor(start * density + repeatLength)
                func index(_ coordinate: CGFloat) -> Int {
                    let wrapped = repeatLength > 0 && coordinate >= endOfTile ? coordinate - repeatLength : coordinate
                    let residue = wrapped.truncatingRemainder(dividingBy: CGFloat(Self.latticeSize))
                    guard residue.isFinite else { return 0 }
                    return Int(residue) & (Self.latticeSize - 1)
                }
                return (0..<count).map { offset in
                    let position = (first + CGFloat(offset) * spacing) * density
                    guard position.isFinite else { return AxisSample(lower: 0, upper: 0, fraction: 0) }
                    let lower = floor(position)
                    return AxisSample(lower: index(lower), upper: index(lower + 1), fraction: Float(position - lower))
                }
            }
        }

        /**
         * @brief 利用预先生成的水平与垂直采样表求值单个像素的四通道噪声结果。
         *
         * @param horizontal 水平轴各倍频程采样表。
         * @param vertical 垂直轴各倍频程采样表。
         * @param x 像素在水平采样表中的索引。
         * @param y 像素在垂直采样表中的索引。
         * @return 归一化后的 RGBA 四通道浮点噪声值。
         */
        func pixel(horizontal: [[AxisSample]], vertical: [[AxisSample]], x: Int, y: Int) -> SIMD4<Float> {
            var sum = SIMD4<Float>.zero
            var amplitude: Float = 1
            for octave in 0..<octaves {
                let x = horizontal[octave][x], y = vertical[octave][y]
                let left = permutation[x.lower], right = permutation[x.upper]
                let mask = Self.latticeSize - 1
                let topLeft = gradients[permutation[(left + y.lower) & mask]]
                let topRight = gradients[permutation[(right + y.lower) & mask]]
                let bottomLeft = gradients[permutation[(left + y.upper) & mask]]
                let bottomRight = gradients[permutation[(right + y.upper) & mask]]
                let dx = x.fraction, dy = y.fraction
                let topA = dx * topLeft.x + dy * topLeft.y
                let topB = (dx - 1) * topRight.x + dy * topRight.y
                let bottomA = dx * bottomLeft.x + (dy - 1) * bottomLeft.y
                let bottomB = (dx - 1) * bottomRight.x + (dy - 1) * bottomRight.y
                let top = topA + x.blend * (topB - topA)
                let bottom = bottomA + x.blend * (bottomB - bottomA)
                let sample = top + y.blend * (bottom - top)
                sum += (fractal ? sample : simd_abs(sample)) * amplitude
                amplitude *= 0.5
            }
            return fractal ? (sum + SIMD4(repeating: 1)) * 0.5 : sum
        }
    }

    /**
     * @brief `feDisplacementMap` 用于选取置换位移分量的颜色通道枚举。
     */
    fileprivate enum Channel: Int {
        /// @brief 红色通道（`R`）。
        case red
        /// @brief 绿色通道（`G`）。
        case green
        /// @brief 蓝色通道（`B`）。
        case blue
        /// @brief 透明度通道（`A`）。
        case alpha

        /**
         * @brief 从 SVG 通道选择器字符串（`R`、`G`、`B`、`A`）构造通道枚举。
         *
         * @param value 属性字符串值。
         */
        init?(_ value: String) {
            switch value {
            case "R": self = .red
            case "G": self = .green
            case "B": self = .blue
            case "A": self = .alpha
            default: return nil
            }
        }

        /**
         * @brief 从 4 字节预乘 RGBA 像素中读取对应通道的非预乘归一化值（0...1）。
         *
         * @param pixel 指向预乘 RGBA 像素的指针；为空时返回 `0`。
         * @return 归一化到 `0...1` 的通道数值。
         */
        func value(in pixel: UnsafePointer<UInt8>?) -> Float {
            guard let pixel else { return 0 }
            let alpha = Float(pixel[Self.alpha.rawValue])
            if self == .alpha { return alpha / 255 }
            return alpha > 0 ? min(1, Float(pixel[rawValue]) / alpha) : 0
        }
    }

    /**
     * @brief SVG `feComponentTransfer` 单通道颜色传递函数类型。
     */
    fileprivate enum Transfer {
        /// @brief 恒等映射（`identity`）。
        case identity
        /// @brief 线性分段查找表插值映射（`table`）。
        case table([Float])
        /// @brief 阶梯离散查找表映射（`discrete`）。
        case discrete([Float])
        /// @brief 线性仿射变换 `slope * C + intercept`（`linear`）。
        case linear(slope: Float, intercept: Float)
        /// @brief 伽马幂函数变换 `amplitude * pow(C, exponent) + offset`（`gamma`）。
        case gamma(amplitude: Float, exponent: Float, offset: Float)

        /**
         * @brief 对单个归一化通道值执行当前传递函数映射。
         *
         * @param value 输入的非预乘通道值（0...1）。
         * @return 映射后的通道值（尚未裁剪至 0...1）。
         */
        func apply(_ value: Float) -> Float {
            switch self {
            case .identity:
                return value
            case .table(let values):
                let position = min(1, value) * Float(values.count - 1)
                let index = Int(position)
                let lower = values[index]
                let upper = values[min(index + 1, values.count - 1)]
                return lower + (position - Float(index)) * (upper - lower)
            case .discrete(let values):
                return values[min(Int(value * Float(values.count)), values.count - 1)]
            case let .linear(slope, intercept):
                return slope * value + intercept
            case let .gamma(amplitude, exponent, offset):
                return amplitude == 0 ? offset : amplitude * pow(value, exponent) + offset
            }
        }
    }

    /**
     * @brief 保存未解算的滤镜或滤镜图元区域属性（`x`/`y`/`width`/`height`）。
     */
    private struct Region {
        /// @brief 区域左上角 X 属性原始字符串。
        let x: String?
        /// @brief 区域左上角 Y 属性原始字符串。
        let y: String?
        /// @brief 区域宽度属性原始字符串。
        let width: String?
        /// @brief 区域高度属性原始字符串。
        let height: String?

        /**
         * @brief 从属性字典读取并校验区域长度语法。
         *
         * @param values 元素属性或计算样式字典。
         * @param units 区域属性所使用的坐标单位空间。
         */
        init?(_ values: [String: String], units: Units) {
            x = values["x"]
            y = values["y"]
            width = values["width"]
            height = values["height"]
            for value in [x, y, width, height].compactMap({ $0 }) {
                guard Self.length(value, extent: 1, units: units) != nil else { return nil }
            }
        }

        /**
         * @brief 将相对或绝对区域属性解算为具体坐标矩形。
         *
         * @param extent 参考基准矩形（对象包围盒或视口）。
         * @param units 区域单位空间。
         * @param defaults 属性缺省时使用的默认矩形。
         * @return 解算后的有效矩形；宽高非正或非有限值时返回 `.null`。
         */
        func resolve(in extent: CGRect, units: Units, defaults: CGRect) -> CGRect {
            let left = x.flatMap { Self.length($0, extent: extent.width, units: units) }.map { $0 + extent.minX } ?? defaults.minX
            let top = y.flatMap { Self.length($0, extent: extent.height, units: units) }.map { $0 + extent.minY } ?? defaults.minY
            let width = width.flatMap { Self.length($0, extent: extent.width, units: units) } ?? defaults.width
            let height = height.flatMap { Self.length($0, extent: extent.height, units: units) } ?? defaults.height
            guard [left, top, width, height].allSatisfy(\.isFinite), width > 0, height > 0 else { return .null }
            return CGRect(x: left, y: top, width: width, height: height)
        }

        /**
         * @brief 按指定单位空间解析单个长度或比例字符串。
         *
         * @param source 原始长度字符串。
         * @param extent 百分比或比例对应的参考边长。
         * @param units 单位空间类型。
         * @return 解析后的长度数值；格式无效时返回 `nil`。
         */
        private static func length(_ source: String, extent: CGFloat, units: Units) -> CGFloat? {
            let value = source.trimmingCharacters(in: .whitespacesAndNewlines)
            if units == .objectBoundingBox, !value.hasSuffix("%") {
                return EBookSVGFilters.number(value).map { $0 * extent }
            }
            // Validate the author value before applying the viewport scale.
            guard let length = EBookFixedPage.length(value, relative: 100) else { return nil }
            return value.hasSuffix("%") ? length * extent / 100 : length
        }
    }

    /**
     * @brief SVG `<filter>` 内部单个已解析的滤镜图元定义。
     */
    private struct Primitive {
        /// @brief 图元对应的运算操作。
        let operation: Operation
        /// @brief 图元依赖的输入源列表。
        let inputs: [Input]
        /// @brief 图元的子区域约束（`x`/`y`/`width`/`height`）。
        let region: Region
        /// @brief 该图元是否在线性 RGB（`linearRGB`）色彩空间下执行。
        let linearRGB: Bool
    }

    /**
     * @brief 完整的 SVG `<filter>` 元素解析结果。
     */
    private struct Definition {
        /// @brief 滤镜整体区域的坐标单位（`filterUnits`）。
        let units: Units
        /// @brief 滤镜图元参数与子区域的坐标单位（`primitiveUnits`）。
        let primitiveUnits: Units
        /// @brief 滤镜整体作用区域。
        let region: Region
        /// @brief 按声明顺序排列的滤镜图元列表。
        let primitives: [Primitive]
        /// @brief 滤镜默认的色彩插值空间是否为线性 RGB。
        let linearRGB: Bool
    }

    /**
     * @brief 滤镜引用查找缓存条目状态。
     */
    private enum Lookup {
        /// @brief 引用目标不存在或形成非法循环。
        case missing
        /// @brief 引用目标存在但包含不受支持的图元或属性。
        case unsupported
        /// @brief 成功解析的滤镜定义。
        case definition(Definition)
    }

    /**
     * @brief 滤镜链中的单个效果项（SVG `<filter>` 引用或 CSS 滤镜函数）。
     */
    private enum Effect {
        /// @brief 指向 SVG `<filter>` 定义的引用。
        case reference(Definition)
        /// @brief 内联 CSS 滤镜函数对应的单个操作。
        case function(Operation)
    }

    /**
     * @brief 已绑定目标几何与变换的可执行滤镜渲染计划。
     */
    struct Plan {
        /**
         * @brief 单个滤镜阶段中的一步具体运算及其子区域解析闭包。
         */
        fileprivate struct Step {
            /// @brief 当前步骤执行的具体像素运算。
            let operation: Operation
            /// @brief 当前步骤消费的输入源列表。
            let inputs: [Input]
            /// @brief 当前步骤的工作色彩空间是否为线性 RGB。
            let linearRGB: Bool
            /// @brief 针对 `feImage` 预加载好的图像载体；其他步骤为 `nil`。
            let artwork: ImageArtwork?
            /// @brief 根据默认子区域计算当前步骤实际子区域的闭包。
            let region: (CGRect) -> CGRect
        }

        /**
         * @brief 滤镜链中的一个独立阶段（对应一次 SVG `<filter>` 引用或 CSS 滤镜函数）。
         */
        fileprivate struct Pass {
            /// @brief 当前阶段在元素局部坐标系下的滤镜作用区域。
            let region: CGRect
            /// @brief 当前阶段内部按顺序执行的图元步骤列表。
            let steps: [Step]
            /// @brief 当前阶段输入准备使用的色彩插值空间是否为线性 RGB。
            let linearRGB: Bool
        }

        /// @brief 所有滤镜阶段区域的并集，决定统一离屏光栅网格的覆盖范围。
        fileprivate let region: CGRect
        /// @brief 从元素局部坐标系到页面坐标系的仿射变换。
        fileprivate let transform: CGAffineTransform
        /// @brief 串联执行的滤镜阶段列表。
        fileprivate let passes: [Pass]
        /// @brief 最终滤镜输出在页面坐标系下与裁剪区求交后的可见边界。
        let bounds: CGRect

        /**
         * @brief 光栅化源内容、依次执行所有滤镜阶段并将结果绘制回目标图形上下文。
         *
         * @param context 目标页面 Core Graphics 上下文。
         * @param limit 可选的外部离屏像素预算上限。
         * @param drawImage 绘制图像资源的回调闭包。
         * @param source 在离屏位图上绘制原始被滤镜元素的回调（参数为位图上下文、缩放倍率与像素预算）。
         */
        func draw(in context: CGContext, limit: Int?, drawImage: EBookFixedPage.DrawImage?,
                  source: (CGContext, CGFloat, Int) -> Void) {
            guard !bounds.isEmpty, bounds.intersects(context.boundingBoxOfClipPath), let first = passes.first else { return }
            let device = transform.concatenating(context.userSpaceToDeviceSpaceTransform)
            // Every pass uses the same pixel grid. Named results are local to each SVG filter reference.
            let work = passes.reduce(0) { total, pass in
                total + max(1, pass.steps.reduce(0) { $0 + $1.operation.pixelWork })
            }
            let budget = min(limit ?? 2_097_152, 12_582_912 / (work + 4))
            guard let raster = RasterGrid.bounded(region: region, device: device, budget: budget, linearRGB: first.linearRGB)
            else { return }
            let graphic = raster.render(in: first.region) { bitmap in
                bitmap.concatenate(transform.inverted())
                source(bitmap, max(raster.scaleX, raster.scaleY), budget / 2)
            }
            var output = Raster(image: graphic, region: first.region)
            for pass in passes {
                output = evaluate(pass, source: output, in: raster, budget: budget / 2, drawImage: drawImage)
            }
            guard let image = output.image else { return }
            context.saveGState()
            context.clip(to: bounds)
            context.concatenate(transform)
            raster.draw(image, in: context)
            context.restoreGState()
        }

        /**
         * @brief 在统一光栅网格上求值单个滤镜阶段的所有图元步骤。
         *
         * @param pass 待执行的滤镜阶段。
         * @param source 上一阶段（或原始图形）输出的光栅图像。
         * @param raster 共享的离屏光栅网格定义。
         * @param budget `feImage` 等嵌套渲染可用的像素预算。
         * @param drawImage 绘制图像资源的回调闭包。
         * @return 当前阶段最终输出的光栅图像及有效区域。
         */
        private func evaluate(_ pass: Pass, source: Raster, in raster: RasterGrid, budget: Int,
                              drawImage: EBookFixedPage.DrawImage?) -> Raster {
            let sourceGrid = raster.workingSpace(linearRGB: pass.linearRGB)
            let input: CGImage?
            if pass.region.contains(source.region) || source.image == nil {
                input = source.image
            } else {
                input = sourceGrid.render(in: pass.region) { sourceGrid.draw(source.image, in: $0) }
            }
            let sourceGraphic = Raster(image: input, region: pass.region)
            var sourceAlpha: Raster?
            var results: [Raster] = []
            for step in pass.steps {
                let inputs = step.inputs.map { input -> Raster in
                    switch input {
                    case .graphic: return sourceGraphic
                    case .alpha:
                        if let sourceAlpha { return sourceAlpha }
                        let image = sourceGrid.silhouette(of: sourceGraphic, color: CGColor(gray: 0, alpha: 1))
                        let alpha = Raster(image: image, region: pass.region)
                        sourceAlpha = alpha
                        return alpha
                    case .result(let index): return results[index]
                    }
                }
                let defaultRegion: CGRect
                if case .tile = step.operation {
                    defaultRegion = pass.region
                } else {
                    let inputRegion = inputs.reduce(CGRect.null) { $0.union($1.region) }
                    defaultRegion = inputRegion.isNull ? pass.region : inputRegion
                }
                let primitive = step.region(defaultRegion)
                let output = primitive.intersection(pass.region)
                let image: CGImage?
                if let artwork = step.artwork {
                    // feImage imports color samples. Subsequent primitives choose their own processing space.
                    let grid = raster.workingSpace(linearRGB: false)
                    image = grid.render(in: output) { canvas in
                        artwork.draw(in: canvas, scale: max(grid.scaleX, grid.scaleY), budget: budget, drawImage: drawImage)
                    }
                } else {
                    let grid = raster.workingSpace(linearRGB: step.linearRGB)
                    image = grid.evaluate(step.operation, inputs: inputs, output: output, primitive: primitive)
                }
                results.append(Raster(image: image, region: output))
            }
            return results.last ?? Raster(image: nil, region: pass.region)
        }
    }

    /**
     * @brief 封装单步滤镜求值产生的光栅图像及其在局部坐标系下的有效区域。
     */
    private struct Raster {
        /// @brief 光栅化结果位图；区域为空或输出透明时为 `nil`。
        let image: CGImage?
        /// @brief 该光栅图像对应的有效局部坐标矩形。
        let region: CGRect
    }

    /**
     * @brief 将指定矢量路径以单色填充并应用高斯近似模糊后直接绘制到目标上下文。
     *
     * @param path 待填充并模糊的矢量路径。
     * @param color 路径填充颜色。
     * @param deviation 水平与垂直方向共用的模糊标准差。
     * @param context 目标 Core Graphics 上下文。
     * @param region 离屏光栅化覆盖的局部坐标区域。
     * @param limit 可选的外部离屏像素预算上限。
     */
    static func drawBlurredShape(_ path: CGPath, color: CGColor, deviation: CGFloat, in context: CGContext,
                                 region: CGRect, limit: Int?) {
        let budget = min(limit ?? 2_097_152, 2_097_152)
        guard let raster = RasterGrid.bounded(region: region, device: context.userSpaceToDeviceSpaceTransform,
                                              budget: budget, linearRGB: false) else { return }
        let source = raster.render(in: region) { bitmap in
            bitmap.setFillColor(color)
            bitmap.addPath(path)
            bitmap.fillPath()
        }
        let result = raster.blur(source, deviation: CGSize(width: deviation, height: deviation))
        raster.draw(result, in: context)
    }

    /**
     * @brief 封装滤镜离屏光栅化网格的分辨率、色彩空间及全部像素级滤镜原语实现。
     */
    private struct RasterGrid {
        /// @brief 网格覆盖的局部坐标矩形。
        let region: CGRect
        /// @brief 离屏位图像素宽度。
        let width: Int
        /// @brief 离屏位图像素高度。
        let height: Int
        /// @brief 是否使用线性 sRGB 工作色彩空间。
        let linearRGB: Bool
        /// @brief 水平方向每局部坐标单位对应的像素数。
        var scaleX: CGFloat { CGFloat(width) / region.width }
        /// @brief 垂直方向每局部坐标单位对应的像素数。
        var scaleY: CGFloat { CGFloat(height) / region.height }
        /// @brief 像素空间下的完整位图矩形 `(0, 0, width, height)`。
        private var pixels: CGRect { CGRect(x: 0, y: 0, width: width, height: height) }
        /// @brief 与 `linearRGB` 对应的 Core Graphics 工作色彩空间。
        private var colorSpace: CGColorSpace {
            CGColorSpace(name: linearRGB ? CGColorSpace.linearSRGB : CGColorSpace.sRGB)!
        }

        /**
         * @brief 按设备变换和像素预算创建分辨率受控的离屏光栅网格。
         *
         * @param region 局部坐标系下需要覆盖的滤镜区域。
         * @param device 局部坐标系到设备像素空间的合成仿射变换。
         * @param budget 允许分配的最大像素总数。
         * @param linearRGB 初始工作空间是否为线性 RGB。
         * @return 区域与预算合法时返回 `RasterGrid`，否则返回 `nil`。
         */
        static func bounded(region: CGRect, device: CGAffineTransform, budget: Int, linearRGB: Bool) -> Self? {
            let width = region.width * hypot(device.a, device.b)
            let height = region.height * hypot(device.c, device.d)
            guard width.isFinite, height.isFinite, width > 0, height > 0, budget > 0 else { return nil }
            let density = min(1, 4096 / width, 4096 / height, sqrt(CGFloat(budget) / width / height))
            return Self(region: region, width: max(1, Int(width * density)), height: max(1, Int(height * density)),
                        linearRGB: linearRGB)
        }

        /**
         * @brief 返回具有相同几何分辨率但切换至指定工作色彩空间的网格副本。
         *
         * @param linearRGB 目标工作空间是否为线性 RGB。
         * @return 切换色彩空间后的 `RasterGrid`。
         */
        func workingSpace(linearRGB: Bool) -> Self {
            RasterGrid(region: region, width: width, height: height, linearRGB: linearRGB)
        }

        /**
         * @brief 分配一块 8 位预乘 RGBA 大端序离屏位图上下文。
         *
         * @return 新建的 `CGContext`，内存不足或参数非法时返回 `nil`。
         */
        private func bitmap() -> CGContext? {
            return CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                             space: colorSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                                 | CGBitmapInfo.byteOrder32Big.rawValue)
        }

        /**
         * @brief 在当前网格上配置坐标系并裁剪到 `output` 后执行绘制，返回生成的位图。
         *
         * @param output 局部坐标系下的输出裁剪矩形。
         * @param content 在配置好变换的位图上下文中执行的绘制闭包。
         * @return 绘制生成的 `CGImage`；区域为空或无法分配位图时返回 `nil`。
         */
        func render(in output: CGRect, _ content: (CGContext) -> Void) -> CGImage? {
            guard !output.isEmpty, let bitmap = bitmap() else { return nil }
            bitmap.translateBy(x: 0, y: CGFloat(height))
            bitmap.scaleBy(x: scaleX, y: -scaleY)
            bitmap.translateBy(x: -region.minX, y: -region.minY)
            bitmap.clip(to: output)
            content(bitmap)
            return bitmap.makeImage()
        }

        /**
         * @brief 将与网格对齐的位图按 Y 轴翻转规则绘制到局部坐标系上下文中。
         *
         * @param image 待绘制的光栅图像；为 `nil` 时直接返回。
         * @param context 目标 Core Graphics 上下文。
         * @param offset 可选的局部坐标系平移偏移量。
         */
        func draw(_ image: CGImage?, in context: CGContext, offset: CGSize = .zero) {
            guard let image else { return }
            context.saveGState()
            context.translateBy(x: region.minX + offset.width, y: region.maxY + offset.height)
            context.scaleBy(x: 1, y: -1)
            context.draw(image, in: CGRect(origin: .zero, size: region.size))
            context.restoreGState()
        }

        /**
         * @brief 提取输入光栅图像的 Alpha 轮廓并用指定纯色填充生成剪影图像。
         *
         * @param input 输入光栅图像。
         * @param color 剪影填充颜色。
         * @return 着色后的剪影 `CGImage`；输入图像为空时返回 `nil`。
         */
        func silhouette(of input: Raster, color: CGColor) -> CGImage? {
            guard input.image != nil else { return nil }
            return render(in: input.region) { context in
                draw(input.image, in: context)
                context.setBlendMode(.sourceIn)
                context.setFillColor(color)
                context.fill(region)
            }
        }

        /**
         * @brief 分发并执行指定的滤镜原语操作。
         *
         * @param operation 待求值的滤镜操作。
         * @param inputs 已准备好的输入光栅数组。
         * @param output 与滤镜总区域求交后的输出裁剪矩形。
         * @param primitive 图元自身声明的完整子区域（供湍流平铺等使用）。
         * @return 求值生成的 `CGImage`；无输出时返回 `nil`。
         */
        func evaluate(_ operation: Operation, inputs: [Raster], output: CGRect, primitive: CGRect) -> CGImage? {
            switch operation {
            case .passthrough:
                return render(in: output) { draw(inputs[0].image, in: $0) }
            case .blur(let deviation):
                return render(in: output) { draw(blur(inputs[0].image, deviation: deviation), in: $0) }
            case let .gaussianBlur(deviation, edge):
                return gaussianBlur(inputs[0], deviation: deviation, edge: edge, output: output)
            case .convolution(let kernel):
                return convolve(inputs[0], kernel: kernel, output: output)
            case .lighting(let light):
                return illuminate(inputs[0], light: light, output: output)
            case let .morphology(radius, dilates):
                return morphology(inputs[0].image, radius: radius, dilates: dilates, output: output)
            case let .displacement(scale, horizontal, vertical):
                return displace(inputs[0].image, using: inputs[1].image, scale: scale,
                                horizontal: horizontal, vertical: vertical, output: output)
            case .offset(let offset):
                return render(in: output) { draw(inputs[0].image, in: $0, offset: offset) }
            case .flood(let color):
                return render(in: output) {
                    $0.setFillColor(color)
                    $0.fill(output)
                }
            case .image: return nil
            case .turbulence(let noise):
                return texture(noise, output: output, tile: primitive)
            case .tile:
                return tile(inputs[0], output: output)
            case .composite(let mode):
                return render(in: output) {
                    draw(inputs[1].image, in: $0)
                    // A transparent source still affects some Porter-Duff operators.
                    guard let source = inputs[0].image else {
                        if [.sourceIn, .sourceOut].contains(mode) { $0.clear(output) }
                        return
                    }
                    $0.setBlendMode(mode)
                    draw(source, in: $0)
                }
            case .arithmetic(let k):
                return mapPixels(inputs[0].image, second: inputs[1].image, output: output) { a, b in
                    let rgba = a * b * k.x + a * k.y + b * k.z + SIMD4(repeating: k.w)
                    let alpha = Self.unit(rgba.w)
                    return SIMD4(min(alpha, Self.unit(rgba.x)), min(alpha, Self.unit(rgba.y)),
                                 min(alpha, Self.unit(rgba.z)), alpha)
                }
            case let .colorMatrix(matrix, bias):
                return adjustColor(inputs[0], output: output) { matrix * $0 + bias }
            case .transfer(let channels):
                return adjustColor(inputs[0], output: output) {
                    SIMD4(channels[0].apply($0.x), channels[1].apply($0.y),
                          channels[2].apply($0.z), channels[3].apply($0.w))
                }
            case .merge:
                return render(in: output) { context in
                    for input in inputs { draw(input.image, in: context) }
                }
            case let .shadow(offset, deviation, color):
                let shadow = blur(silhouette(of: inputs[0], color: color), deviation: deviation)
                return render(in: output) {
                    draw(shadow, in: $0, offset: offset)
                    draw(inputs[0].image, in: $0)
                }
            }
        }

        /**
         * @brief 将浮点通道值钳位到 `[0, 1]` 区间，并将 `NaN` 映射为 `0`。
         *
         * @param value 待钳位的浮点值。
         * @return 钳位后的安全单位区间值。
         */
        private static func unit(_ value: Float) -> Float {
            value.isNaN ? 0 : min(1, max(0, value))
        }

        /**
         * @brief 在非预乘（straight）RGBA 通道上逐像素应用颜色变换，并重新预乘输出。
         *
         * @param input 输入光栅图像。
         * @param output 输出裁剪矩形。
         * @param adjust 接收非预乘 RGBA 向量并返回变换后向量的闭包。
         * @return 颜色调整后的 `CGImage`。
         */
        private func adjustColor(_ input: Raster, output: CGRect, _ adjust: (SIMD4<Float>) -> SIMD4<Float>) -> CGImage? {
            mapPixels(input.image, output: output) { premultiplied, _ in
                // SVG color transforms take straight channel values. Transparent samples have no color.
                let alpha = premultiplied.w
                var straight = alpha > 0 ? premultiplied / alpha : .zero
                straight.w = alpha
                let channels = adjust(straight)
                let newAlpha = Self.unit(channels.w)
                return SIMD4(Self.unit(channels.x) * newAlpha, Self.unit(channels.y) * newAlpha,
                             Self.unit(channels.z) * newAlpha, newAlpha)
            }
        }

        /**
         * @brief 对一张或两张输入位图执行逐像素浮点 RGBA 变换并裁剪到输出区域。
         *
         * @param first 第一张输入位图。
         * @param second 可选的第二张输入位图（供算术合成等双输入操作使用）。
         * @param output 局部坐标系下的输出裁剪矩形。
         * @param transform 逐像素变换函数，输入两个归一化预乘 RGBA 向量并返回输出向量。
         * @return 生成的位图图像；分配失败或输出为空时返回 `nil`。
         */
        private func mapPixels(_ first: CGImage?, second: CGImage? = nil, output: CGRect,
                               _ transform: (SIMD4<Float>, SIMD4<Float>) -> SIMD4<Float>) -> CGImage? {
            guard !output.isEmpty, let target = bitmap(), let data = target.data else { return nil }
            if let first { target.draw(first, in: pixels) }
            let other = second.flatMap { _ in bitmap() }
            if let second {
                guard let other else { return nil }
                other.draw(second, in: pixels)
            }
            let buffer = data.assumingMemoryBound(to: UInt8.self)
            let otherBuffer = other?.data?.assumingMemoryBound(to: UInt8.self)
            func read(_ bytes: UnsafePointer<UInt8>) -> SIMD4<Float> {
                SIMD4(Float(bytes[0]), Float(bytes[1]), Float(bytes[2]), Float(bytes[3])) * (1.0 / 255)
            }
            for row in 0..<height {
                let targetRow = buffer.advanced(by: row * target.bytesPerRow)
                let otherRow = otherBuffer?.advanced(by: row * (other?.bytesPerRow ?? 0))
                for column in 0..<width {
                    let offset = column * 4
                    let pixel = targetRow.advanced(by: offset)
                    let a = read(UnsafePointer(pixel))
                    let b = otherRow.map { read(UnsafePointer($0.advanced(by: offset))) } ?? .zero
                    let adjusted = transform(a, b) * Float(255)
                    pixel[0] = UInt8(adjusted.x.rounded())
                    pixel[1] = UInt8(adjusted.y.rounded())
                    pixel[2] = UInt8(adjusted.z.rounded())
                    pixel[3] = UInt8(adjusted.w.rounded())
                }
            }
            guard let image = target.makeImage() else { return nil }
            if output == region { return image }
            return render(in: output) { draw(image, in: $0) }
        }

        /**
         * @brief 将局部坐标矩形映射到连续浮点像素坐标系。
         *
         * @param rect 局部坐标系下的矩形。
         * @return 像素坐标系下的浮点矩形。
         */
        private func pixelBounds(_ rect: CGRect) -> CGRect {
            CGRect(x: (rect.minX - region.minX) * scaleX, y: (rect.minY - region.minY) * scaleY,
                   width: rect.width * scaleX, height: rect.height * scaleY)
        }

        /**
         * @brief 将局部坐标矩形转换为对齐整数像素边界且限制在位图范围内的矩形。
         *
         * @param rect 局部坐标系下的矩形。
         * @return 像素空间内的整数有效矩形。
         */
        private func pixelRect(_ rect: CGRect) -> CGRect {
            pixelBounds(rect).integral.intersection(pixels)
        }

        /**
         * @brief 对输入光栅执行 `feConvolveMatrix` 空间卷积滤波（支持双线性步长采样与边缘模式）。
         *
         * @param input 输入光栅图像。
         * @param kernel 已解析的卷积核参数。
         * @param output 输出裁剪矩形。
         * @return 卷积后的位图图像；无法分配或区域为空时返回 `nil`。
         */
        private func convolve(_ input: Raster, kernel: Convolution, output: CGRect) -> CGImage? {
            guard !output.isEmpty, let source = bitmap(), let target = bitmap(),
                  let sourceBytes = source.data?.assumingMemoryBound(to: UInt8.self),
                  let targetBytes = target.data?.assumingMemoryBound(to: UInt8.self) else { return nil }
            let extent = pixelRect(output)
            guard !extent.isEmpty else { return nil }
            let inputExtent = input.region.isEmpty ? .null : pixelRect(input.region)
            let stepX = kernel.spacing.map { $0.width * scaleX } ?? 1
            let stepY = kernel.spacing.map { $0.height * scaleY } ?? 1
            guard (stepX * CGFloat(kernel.columns)).isFinite, (stepY * CGFloat(kernel.rows)).isFinite else {
                return render(in: output) { draw(input.image, in: $0) }
            }
            if let image = input.image { source.draw(image, in: pixels) }
            let xRange = Int(extent.minX)..<Int(extent.maxX)
            let yRange = Int(extent.minY)..<Int(extent.maxY)
            func samples(_ range: Range<Int>, in inputRange: Range<Int>, offset: Int, spacing: CGFloat) -> [Convolution.Sample] {
                range.map { Convolution.Sample(CGFloat($0) + CGFloat(offset) * spacing, within: inputRange, edge: kernel.edge) }
            }
            let horizontal: [[Convolution.Sample]]
            let vertical: [[Convolution.Sample]]
            if inputExtent.isEmpty {
                horizontal = []
                vertical = []
            } else {
                let inputX = Int(inputExtent.minX)..<Int(inputExtent.maxX)
                let inputY = Int(inputExtent.minY)..<Int(inputExtent.maxY)
                horizontal = (0..<kernel.columns).map { samples(xRange, in: inputX, offset: $0 - kernel.targetX, spacing: stepX) }
                vertical = (0..<kernel.rows).map { samples(yRange, in: inputY, offset: $0 - kernel.targetY, spacing: stepY) }
            }
            func read(_ x: Int, _ y: Int) -> SIMD4<Float> {
                guard x >= 0, y >= 0 else { return .zero }
                let pixel = sourceBytes.advanced(by: y * source.bytesPerRow + 4 * x)
                let alpha = Float(pixel[3]) / 255
                if alpha == 0 { return .zero }
                let divisor: Float = kernel.preserveAlpha ? Float(pixel[3]) : 255
                return SIMD4(Float(pixel[0]) / divisor, Float(pixel[1]) / divisor, Float(pixel[2]) / divisor, alpha)
            }
            func sample(_ column: Convolution.Sample, _ row: Convolution.Sample) -> SIMD4<Float> {
                func scanline(_ y: Int) -> SIMD4<Float> {
                    let left = read(column.lower, y)
                    guard column.fraction > 0 else { return left }
                    return left + (read(column.upper, y) - left) * column.fraction
                }
                let top = scanline(row.lower)
                guard row.fraction > 0 else { return top }
                return top + (scanline(row.upper) - top) * row.fraction
            }
            for (sourceY, y) in yRange.enumerated() {
                let targetRow = targetBytes.advanced(by: y * target.bytesPerRow)
                for (sourceX, x) in xRange.enumerated() {
                    var sum = SIMD4<Float>.zero
                    if !horizontal.isEmpty {
                        for tap in kernel.taps {
                            sum += sample(horizontal[tap.column][sourceX], vertical[tap.row][sourceY]) * tap.weight
                        }
                    }
                    let alpha = kernel.preserveAlpha ? read(x, y).w : Self.unit(sum.w + kernel.bias)
                    let pixel = targetRow.advanced(by: 4 * x)
                    for channel in 0..<3 {
                        let value = kernel.preserveAlpha
                            ? Self.unit(sum[channel] + kernel.bias) * alpha
                            : min(alpha, Self.unit(sum[channel] + kernel.bias * alpha))
                        pixel[channel] = UInt8((value * 255).rounded())
                    }
                    pixel[3] = UInt8((alpha * 255).rounded())
                }
            }
            guard let filtered = target.makeImage() else { return nil }
            if output == region { return filtered }
            return render(in: output) { draw(filtered, in: $0) }
        }

        /**
         * @brief 光照法线估算在单个像素位置上使用的前/中/后 Sobel 差分采样参数。
         */
        private struct LightingSamples {
            /// @brief 当前位置向负方向偏移一步的采样索引。
            let before: Convolution.Sample
            /// @brief 当前位置的中心采样索引。
            let center: Convolution.Sample
            /// @brief 当前位置向正方向偏移一步的采样索引。
            let after: Convolution.Sample
            /// @brief 负侧边界差分权重（处于左/上边界时为 0，其余为 1）。
            let beforeWeight: Double
            /// @brief 正侧边界差分权重（处于右/下边界时为 0，其余为 1）。
            let afterWeight: Double
            /// @brief 对应 SVG 规范 Sobel 边界/内部核的导数归一化系数。
            let derivative: Double

            /**
             * @brief 为给定像素索引构造单轴 Sobel 差分采样描述。
             *
             * @param index 当前像素整数坐标。
             * @param step 差分步长（像素单位）。
             * @param range 输入图像在当前轴上的有效像素范围。
             */
            init(_ index: Int, step: CGFloat, within range: Range<Int>) {
                let inside = range.contains(index)
                let edge: RasterEdge = inside ? .duplicate : .none
                center = Convolution.Sample(CGFloat(index), within: range, edge: edge)
                before = Convolution.Sample(CGFloat(index) - step, within: range, edge: edge)
                after = Convolution.Sample(CGFloat(index) + step, within: range, edge: edge)
                beforeWeight = inside && index == range.lowerBound ? 0 : 1
                afterWeight = inside && index == range.upperBound - 1 ? 0 : 1
                let sides = beforeWeight + afterWeight
                derivative = sides == 0 ? 0 : 2 / sides
            }

            /// @brief 垂直于差分轴方向的平滑权重总和（角点为 3，边上为 3，内部为 4）。
            var smoothingWeight: Double { 2 + beforeWeight + afterWeight }
            /// @brief 负侧有效采样点（负侧权重为 0 时退化为中心点）。
            var lower: Convolution.Sample { beforeWeight == 0 ? center : before }
            /// @brief 正侧有效采样点（正侧权重为 0 时退化为中心点）。
            var upper: Convolution.Sample { afterWeight == 0 ? center : after }
        }

        /**
         * @brief 以输入图像的 Alpha 通道为高度场计算 `feDiffuseLighting` 或 `feSpecularLighting` 着色结果。
         *
         * @param input 作为高度场来源的输入光栅图像。
         * @param light 光源与材质反射参数。
         * @param output 输出裁剪矩形。
         * @return 光照着色生成的位图图像。
         */
        private func illuminate(_ input: Raster, light: Lighting, output: CGRect) -> CGImage? {
            guard !output.isEmpty, let source = bitmap(), let target = bitmap(),
                  let sourceBytes = source.data?.assumingMemoryBound(to: UInt8.self),
                  let targetBytes = target.data?.assumingMemoryBound(to: UInt8.self),
                  let components = light.color.converted(to: colorSpace, intent: .defaultIntent, options: nil)?.components
            else { return nil }
            let extent = pixelRect(output)
            guard !extent.isEmpty else { return nil }
            let basis = light.objectBounds ?? CGRect(x: 0, y: 0, width: 1, height: 1)
            guard !basis.isEmpty else { return render(in: output) { draw(input.image, in: $0) } }
            let densityX = basis.width * scaleX
            let densityY = basis.height * scaleY
            let spacing = light.spacing ?? CGSize(width: 1 / densityX, height: 1 / densityY)
            let stepX = spacing.width * densityX
            let stepY = spacing.height * densityY
            guard stepX.isFinite, stepY.isFinite else { return render(in: output) { draw(input.image, in: $0) } }
            let xRange = Int(extent.minX)..<Int(extent.maxX)
            let yRange = Int(extent.minY)..<Int(extent.maxY)
            let inputExtent = input.region.isEmpty ? .null : pixelRect(input.region)
            let horizontal: [LightingSamples]
            let vertical: [LightingSamples]
            if let image = input.image, !inputExtent.isEmpty {
                source.draw(image, in: pixels)
                let inputX = Int(inputExtent.minX)..<Int(inputExtent.maxX)
                let inputY = Int(inputExtent.minY)..<Int(inputExtent.maxY)
                horizontal = xRange.map { LightingSamples($0, step: stepX, within: inputX) }
                vertical = yRange.map { LightingSamples($0, step: stepY, within: inputY) }
            } else {
                horizontal = []
                vertical = []
            }
            func alpha(_ x: Int, _ y: Int) -> Double {
                guard x >= 0, y >= 0 else { return 0 }
                return Double(sourceBytes[y * source.bytesPerRow + 4 * x + 3]) / 255
            }
            func sample(_ x: Convolution.Sample, _ y: Convolution.Sample) -> Double {
                func scanline(_ row: Int) -> Double {
                    let left = alpha(x.lower, row)
                    return x.fraction == 0 ? left : left + (alpha(x.upper, row) - left) * Double(x.fraction)
                }
                let top = scanline(y.lower)
                return y.fraction == 0 ? top : top + (scanline(y.upper) - top) * Double(y.fraction)
            }
            let eye = SIMD3<Double>(0, 0, 1)
            let rgb = SIMD3<Double>(Double(components[0]), Double(components[1]), Double(components[2]))
            for (row, y) in yRange.enumerated() {
                let targetRow = targetBytes.advanced(by: y * target.bytesPerRow)
                let pointY = Double((region.minY - basis.minY) / basis.height + (CGFloat(y) + 0.5) / densityY)
                for (column, x) in xRange.enumerated() {
                    var normal = eye
                    var depth = 0.0
                    if !horizontal.isEmpty, light.surfaceScale != 0 {
                        let h = horizontal[column]
                        let v = vertical[row]
                        let topLeft = sample(h.lower, v.lower)
                        let topRight = sample(h.upper, v.lower)
                        let bottomLeft = sample(h.lower, v.upper)
                        let bottomRight = sample(h.upper, v.upper)
                        // The side and center weights give the SVG Sobel kernels at edges and corners.
                        let dx = (topRight - topLeft) * v.beforeWeight
                            + 2 * (sample(h.upper, v.center) - sample(h.lower, v.center))
                            + (bottomRight - bottomLeft) * v.afterWeight
                        let dy = (bottomLeft - topLeft) * h.beforeWeight
                            + 2 * (sample(h.center, v.upper) - sample(h.center, v.lower))
                            + (bottomRight - topRight) * h.afterWeight
                        normal = Lighting.normalized(SIMD3(
                            -light.surfaceScale * dx * h.derivative / v.smoothingWeight / Double(spacing.width),
                            -light.surfaceScale * dy * v.derivative / h.smoothingWeight / Double(spacing.height), 1))
                        depth = light.surfaceScale * alpha(x, y)
                    }
                    let pointX = Double((region.minX - basis.minX) / basis.width + (CGFloat(x) + 0.5) / densityX)
                    let ray = light.source.ray(at: SIMD3(pointX, pointY, depth))
                    let response: Double
                    if let exponent = light.specularExponent {
                        let halfway = Lighting.normalized(ray.direction + eye)
                        response = ray.direction == .zero ? 0 : pow(max(0, simd_dot(normal, halfway)), exponent)
                    } else {
                        response = max(0, simd_dot(normal, ray.direction))
                    }
                    let channels = rgb * (response * ray.strength * light.constant)
                    let pixel = targetRow.advanced(by: 4 * x)
                    for channel in 0..<3 {
                        pixel[channel] = UInt8((Self.unit(Float(channels[channel])) * 255).rounded())
                    }
                    // The specular RGB is already premultiplied by its maximum channel.
                    pixel[3] = light.specularExponent == nil ? 255 : max(pixel[0], pixel[1], pixel[2])
                }
            }
            guard let illuminated = target.makeImage() else { return nil }
            if output == region { return illuminated }
            return render(in: output) { draw(illuminated, in: $0) }
        }

        /**
         * @brief 生成 `feTurbulence` 程序化噪声纹理位图。
         *
         * @param noise 已初始化的噪声生成器。
         * @param output 输出裁剪矩形。
         * @param tile 无缝拼接计算所依据的图元子区域。
         * @return 生成的噪声位图图像。
         */
        private func texture(_ noise: Noise, output: CGRect, tile: CGRect) -> CGImage? {
            guard !output.isEmpty, let bitmap = bitmap(),
                  let buffer = bitmap.data?.assumingMemoryBound(to: UInt8.self) else { return nil }
            let extent = pixelRect(output)
            guard !extent.isEmpty else { return nil }
            let xRange = Int(extent.minX)..<Int(extent.maxX), yRange = Int(extent.minY)..<Int(extent.maxY)
            let horizontal = noise.samples(count: xRange.count, first: region.minX + (extent.minX + 0.5) / scaleX - noise.origin.x,
                                           spacing: 1 / scaleX, start: tile.minX - noise.origin.x,
                                           size: tile.width, frequency: noise.frequency.width)
            let vertical = noise.samples(count: yRange.count, first: region.minY + (extent.minY + 0.5) / scaleY - noise.origin.y,
                                         spacing: 1 / scaleY, start: tile.minY - noise.origin.y,
                                         size: tile.height, frequency: noise.frequency.height)
            for (sourceY, row) in yRange.enumerated() {
                let base = buffer.advanced(by: row * bitmap.bytesPerRow)
                for (sourceX, column) in xRange.enumerated() {
                    let color = noise.pixel(horizontal: horizontal, vertical: vertical, x: sourceX, y: sourceY)
                    let alpha = Self.unit(color.w) * 255
                    let pixel = base.advanced(by: column * 4)
                    pixel[0] = UInt8((Self.unit(color.x) * alpha).rounded())
                    pixel[1] = UInt8((Self.unit(color.y) * alpha).rounded())
                    pixel[2] = UInt8((Self.unit(color.z) * alpha).rounded())
                    pixel[3] = UInt8(alpha.rounded())
                }
            }
            guard let image = bitmap.makeImage() else { return nil }
            if output == region { return image }
            return render(in: output) { draw(image, in: $0) }
        }

        /**
         * @brief 执行 `feTile` 操作，将输入光栅的有效子区域周期性平铺填充至输出区域。
         *
         * @param input 提供平铺瓦片源的输入光栅图像。
         * @param output 目标填充区域矩形。
         * @return 平铺后的位图图像。
         */
        private func tile(_ input: Raster, output: CGRect) -> CGImage? {
            guard !input.region.isEmpty, !output.isEmpty, let image = input.image,
                  let source = bitmap(), let target = bitmap(),
                  let sourcePixels = source.data?.assumingMemoryBound(to: UInt32.self),
                  let targetPixels = target.data?.assumingMemoryBound(to: UInt32.self) else { return nil }
            let extent = pixelRect(output)
            guard !extent.isEmpty else { return nil }
            source.draw(image, in: pixels)
            func sampleIndices(_ range: Range<Int>, tileStart: CGFloat, tileLength: CGFloat, limit: Int) -> [Int] {
                let tileEnd = tileStart + tileLength
                let firstFull = min(limit - 1, max(0, Int(ceil(tileStart))))
                let lastFull = min(limit - 1, max(0, Int(floor(tileEnd)) - 1))
                let center = min(limit - 1, max(0, Int(floor(tileStart + tileLength / 2))))
                guard tileLength > 0, firstFull <= lastFull else { return Array(repeating: center, count: range.count) }
                return range.map { index in
                    let distance = (CGFloat(index) + 0.5 - tileStart).truncatingRemainder(dividingBy: tileLength)
                    let local = distance < 0 ? distance + tileLength : distance
                    // Discard fractional edge coverage from the input primitive's raster clip.
                    // Repeating those partially covered boundary pixels creates seams at non-integral zoom.
                    return min(lastFull, max(firstFull, Int(floor(tileStart + local))))
                }
            }
            let xRange = Int(extent.minX)..<Int(extent.maxX), yRange = Int(extent.minY)..<Int(extent.maxY)
            let columns = sampleIndices(xRange, tileStart: (input.region.minX - region.minX) * scaleX,
                                        tileLength: input.region.width * scaleX, limit: width)
            let rows = sampleIndices(yRange, tileStart: (input.region.minY - region.minY) * scaleY,
                                     tileLength: input.region.height * scaleY, limit: height)
            let sourceStride = source.bytesPerRow / MemoryLayout<UInt32>.stride
            let targetStride = target.bytesPerRow / MemoryLayout<UInt32>.stride
            for (offset, row) in rows.enumerated() {
                let inputRow = sourcePixels.advanced(by: row * sourceStride)
                let outputRow = targetPixels.advanced(by: (yRange.lowerBound + offset) * targetStride + xRange.lowerBound)
                for (column, originalColumn) in columns.enumerated() {
                    outputRow[column] = inputRow[originalColumn]
                }
            }
            guard let tiled = target.makeImage() else { return nil }
            if output == region { return tiled }
            return render(in: output) { draw(tiled, in: $0) }
        }

        /**
         * @brief 借助 Accelerate `vImage` 执行 `feMorphology` 形态学膨胀（最大值）或腐蚀（最小值）滤波。
         *
         * @param image 输入位图图像。
         * @param radius 局部坐标系下的水平与垂直滤波半径。
         * @param dilates 为 `true` 时执行膨胀，为 `false` 时执行腐蚀。
         * @param output 输出裁剪矩形。
         * @return 形态学处理后的位图图像。
         */
        private func morphology(_ image: CGImage?, radius: CGSize, dilates: Bool, output: CGRect) -> CGImage? {
            guard let image, !output.isEmpty else { return nil }
            let horizontal = Int(min(CGFloat(width - 1), floor(max(0, radius.width) * scaleX)))
            let vertical = Int(min(CGFloat(height - 1), floor(max(0, radius.height) * scaleY)))
            // A disabled primitive still converts the input to its working space and clips it.
            guard radius.width > 0, radius.height > 0, horizontal > 0 || vertical > 0 else {
                return render(in: output) { draw(image, in: $0) }
            }
            // Samples beyond the finite source grid are transparent black. They only affect erosion.
            if !dilates, width <= 2 * horizontal || height <= 2 * vertical { return nil }
            let valid = dilates ? output : output.intersection(region.insetBy(dx: CGFloat(horizontal) / scaleX,
                                                                              dy: CGFloat(vertical) / scaleY))
            guard !valid.isEmpty, let first = bitmap(), let second = bitmap(),
                  let firstData = first.data, let secondData = second.data else { return nil }
            first.draw(image, in: pixels)
            var source = vImage_Buffer(data: firstData, height: vImagePixelCount(height), width: vImagePixelCount(width),
                                       rowBytes: first.bytesPerRow)
            var target = vImage_Buffer(data: secondData, height: vImagePixelCount(height), width: vImagePixelCount(width),
                                       rowBytes: second.bytesPerRow)
            let rows = vImagePixelCount(vertical * 2 + 1)
            let columns = vImagePixelCount(horizontal * 2 + 1)
            let result = dilates
                ? vImageMax_ARGB8888(&source, &target, nil, 0, 0, rows, columns, vImage_Flags(kvImageNoFlags))
                : vImageMin_ARGB8888(&source, &target, nil, 0, 0, rows, columns, vImage_Flags(kvImageNoFlags))
            guard result == kvImageNoError, let filtered = second.makeImage() else { return nil }
            return render(in: valid) { draw(filtered, in: $0) }
        }

        /**
         * @brief 执行 `feDisplacementMap` 像素位移重采样，按置换图指定通道双线性采样源图像。
         *
         * @param image 待置换的源图像（保留其自身色彩空间）。
         * @param map 提供水平与垂直偏移量的置换贴图图像。
         * @param scale 局部坐标系下的置换幅度系数。
         * @param horizontal 决定水平偏移量的置换图通道。
         * @param vertical 决定垂直偏移量的置换图通道。
         * @param output 输出裁剪矩形。
         * @return 置换重采样后的位图图像。
         */
        private func displace(_ image: CGImage?, using map: CGImage?, scale: CGSize,
                              horizontal: Channel, vertical: Channel, output: CGRect) -> CGImage? {
            guard let image, !output.isEmpty else { return nil }
            // Only the displacement map uses color-interpolation-filters. Preserve the artwork's samples.
            let sourceGrid = workingSpace(linearRGB: image.colorSpace?.name == CGColorSpace.linearSRGB)
            guard scale != .zero else { return sourceGrid.render(in: output) { sourceGrid.draw(image, in: $0) } }
            guard let source = sourceGrid.bitmap(), let target = sourceGrid.bitmap(),
                  let sourceBytes = source.data?.assumingMemoryBound(to: UInt8.self),
                  let targetBytes = target.data?.assumingMemoryBound(to: UInt8.self) else { return nil }
            source.draw(image, in: pixels)
            let displacement = map.flatMap { _ in bitmap() }
            if let map {
                guard let displacement else { return nil }
                displacement.draw(map, in: pixels)
            }
            let mapBytes = displacement?.data?.assumingMemoryBound(to: UInt8.self)
            let dx = Float(scale.width * scaleX), dy = Float(scale.height * scaleY)
            func read(_ x: Int, _ y: Int) -> SIMD4<Float> {
                guard (0..<width).contains(x), (0..<height).contains(y) else { return .zero }
                let value = sourceBytes.advanced(by: y * source.bytesPerRow + 4 * x)
                return SIMD4(Float(value[0]), Float(value[1]), Float(value[2]), Float(value[3]))
            }
            for y in 0..<height {
                let mapRow = mapBytes?.advanced(by: y * (displacement?.bytesPerRow ?? 0))
                let targetRow = targetBytes.advanced(by: y * target.bytesPerRow)
                for x in 0..<width {
                    let channels = mapRow.map { UnsafePointer($0.advanced(by: 4 * x)) }
                    let sampleX = Float(x) + dx * (horizontal.value(in: channels) - 0.5)
                    let sampleY = Float(y) + dy * (vertical.value(in: channels) - 0.5)
                    guard sampleX > -1, sampleX < Float(width), sampleY > -1, sampleY < Float(height) else { continue }
                    let left = Int(floor(sampleX)), top = Int(floor(sampleY))
                    let xFraction = sampleX - Float(left), yFraction = sampleY - Float(top)
                    let topRow = read(left, top) * (1 - xFraction) + read(left + 1, top) * xFraction
                    let bottomRow = read(left, top + 1) * (1 - xFraction) + read(left + 1, top + 1) * xFraction
                    let value = topRow * (1 - yFraction) + bottomRow * yFraction
                    let pixel = targetRow.advanced(by: 4 * x)
                    for channel in 0..<4 { pixel[channel] = UInt8(clamping: Int(value[channel].rounded())) }
                }
            }
            guard let filtered = target.makeImage() else { return nil }
            return sourceGrid.render(in: output) { sourceGrid.draw(filtered, in: $0) }
        }

        /**
         * @brief 计算三遍盒式模糊近似高斯核所需的三个奇数窗口宽度。
         *
         * @param deviation 像素单位的高斯标准差。
         * @return 长度为 3 的奇数窗口宽度数组。
         */
        private static func blurBoxWidths(_ deviation: CGFloat) -> [Int] {
            let sigma = min(1024, max(0, deviation))
            let ideal = sqrt(4 * sigma * sigma + 1)
            let lower = max(1, Int(ideal) | 1)
            let low = CGFloat(lower > Int(ideal) ? lower - 2 : lower)
            let smallCount = Int(((12 * sigma * sigma - 3 * low * low - 12 * low - 9) / (-4 * low - 4)).rounded())
            return (0..<3).map { max(1, Int(low) + ($0 < smallCount ? 0 : 2)) }
        }

        /**
         * @brief 一维可分离高斯模糊扫描线卷积器（小标准差用精确高斯核，大标准差用三遍盒式近似）。
         */
        private struct GaussianScanline {
            /// @brief 含边缘扩展半径的输入像素索引映射表（越界透明像素记为 `-1`）。
            let samples: [Int]
            /// @brief 小标准差时使用的精确离散高斯权重表；启用盒式近似时为空。
            let weights: [Float]
            /// @brief 大标准差时使用的三遍盒式滤波窗口宽度表；启用精确核时为空。
            let boxes: [Int]
            /// @brief 可复用的主扫描线浮点 RGBA 缓冲区。
            var first: [SIMD4<Float>]
            /// @brief 盒式多遍滤波使用的乒乓辅助缓冲区。
            var second: [SIMD4<Float>]

            /**
             * @brief 为单个坐标轴预计算采样映射与滤波核配置。
             *
             * @param deviation 当前轴的像素空间高斯标准差。
             * @param input 输入图像在当前轴上的浮点像素覆盖范围。
             * @param output 输出图像在当前轴上的整数像素范围。
             * @param edge 采样越界时的边缘扩展模式。
             */
            init(deviation: CGFloat, input: Range<CGFloat>, output: Range<Int>, edge: RasterEdge) {
                let radius: Int
                if deviation < 2 {
                    radius = Int(ceil(deviation * 3))
                    let kernel: [Double] = if radius == 0 { [1] } else {
                        (-radius...radius).map { index in
                            let distance = Double(index) / Double(deviation)
                            return exp(-0.5 * distance * distance)
                        }
                    }
                    let sum = kernel.reduce(0, +)
                    weights = kernel.map { Float($0 / sum) }
                    boxes = []
                } else {
                    weights = []
                    boxes = RasterGrid.blurBoxWidths(deviation)
                    radius = boxes.reduce(0) { $0 + $1 / 2 }
                }
                let firstPixel = Int(floor(input.lowerBound))
                let lastPixel = Int(ceil(input.upperBound)) - 1
                // A fractional clip attenuates the boundary pixels when the previous
                // step is rasterized. Extend the nearest fully covered ink instead.
                let middle = Int(floor((input.lowerBound + input.upperBound) / 2))
                let solidStart = Int(ceil(input.lowerBound))
                let solidEnd = Int(floor(input.upperBound)) - 1
                let lower = solidStart <= solidEnd ? solidStart : middle
                let upper = solidStart <= solidEnd ? solidEnd : middle
                let period = input.upperBound - input.lowerBound
                samples = (output.lowerBound - radius..<output.upperBound + radius).map { index in
                    switch edge {
                    case .none:
                        return (firstPixel...lastPixel).contains(index) ? index : -1
                    case .duplicate:
                        return min(upper, max(lower, index))
                    case .wrap:
                        let phase = (CGFloat(index) + 0.5 - input.lowerBound).truncatingRemainder(dividingBy: period)
                        let wrapped = input.lowerBound + (phase < 0 ? period + phase : phase)
                        return min(upper, max(lower, Int(floor(wrapped))))
                    }
                }
                first = Array(repeating: .zero, count: samples.count)
                second = boxes.isEmpty ? [] : first
            }

            /**
             * @brief 对当前单行或单列执行一维卷积并将结果写入目标回调。
             *
             * @param read 按源像素索引读取浮点 RGBA 向量的回调。
             * @param write 按输出偏移写入卷积结果 RGBA 向量的回调。
             */
            mutating func convolve(read: (Int) -> SIMD4<Float>, write: (Int, SIMD4<Float>) -> Void) {
                for (index, sample) in samples.enumerated() {
                    first[index] = sample < 0 ? .zero : read(sample)
                }
                if !weights.isEmpty {
                    for index in 0..<(samples.count - weights.count + 1) {
                        var sum = SIMD4<Float>.zero
                        for tap in weights.indices { sum += first[index + tap] * weights[tap] }
                        write(index, sum)
                    }
                    return
                }
                // Keep the extended input through the intermediate passes. Repeating or
                // clamping already blurred edge pixels would change the result.
                var count = samples.count
                for box in boxes where box > 1 {
                    let factor = 1 / Float(box)
                    var sum = SIMD4<Float>.zero
                    for index in 0..<box { sum += first[index] }
                    count -= box - 1
                    second[0] = sum * factor
                    for index in 1..<count {
                        sum += first[index + box - 1] - first[index - 1]
                        second[index] = sum * factor
                    }
                    swap(&first, &second)
                }
                for index in 0..<count { write(index, first[index]) }
            }
        }

        /**
         * @brief 执行支持 `edgeMode` 的可分离两遍 SVG `feGaussianBlur` 高斯模糊。
         *
         * @param input 输入光栅图像。
         * @param deviation 局部坐标系下的水平与垂直标准差。
         * @param edge 边缘采样模式（`none`/`duplicate`/`wrap`）。
         * @param output 输出裁剪矩形。
         * @return 模糊后的位图图像。
         */
        private func gaussianBlur(_ input: Raster, deviation: CGSize, edge: RasterEdge, output: CGRect) -> CGImage? {
            guard let image = input.image, !input.region.isEmpty, !output.isEmpty else { return nil }
            if deviation == .zero { return render(in: output) { draw(image, in: $0) } }
            let sourceBounds = pixelBounds(input.region).intersection(pixels)
            let sourceRect = sourceBounds.integral
            let targetRect = pixelRect(output)
            guard sourceBounds.minX < sourceBounds.maxX, sourceBounds.minY < sourceBounds.maxY,
                  !targetRect.isEmpty, let source = bitmap(), let target = bitmap(),
                  let sourceBytes = source.data?.assumingMemoryBound(to: UInt8.self),
                  let targetBytes = target.data?.assumingMemoryBound(to: UInt8.self) else { return nil }
            source.draw(image, in: pixels)
            let inputY = Int(sourceRect.minY)..<Int(sourceRect.maxY)
            let outputX = Int(targetRect.minX)..<Int(targetRect.maxX)
            let outputY = Int(targetRect.minY)..<Int(targetRect.maxY)
            var horizontal = GaussianScanline(deviation: deviation.width * scaleX,
                input: sourceBounds.minX..<sourceBounds.maxX, output: outputX, edge: edge)
            var vertical = GaussianScanline(deviation: deviation.height * scaleY,
                input: sourceBounds.minY..<sourceBounds.maxY, output: outputY, edge: edge)
            let rowWidth = outputX.count
            var intermediate = [SIMD4<Float>](repeating: .zero, count: rowWidth * inputY.count)
            // Only the real rows enter the horizontal pass. The vertical pass can
            // extend those rows after convolution, without allocating a padded image.
            for y in inputY {
                let row = sourceBytes.advanced(by: y * source.bytesPerRow)
                let start = (y - inputY.lowerBound) * rowWidth
                horizontal.convolve(read: { x in
                    let pixel = row.advanced(by: x * 4)
                    return SIMD4(Float(pixel[0]), Float(pixel[1]), Float(pixel[2]), Float(pixel[3]))
                }, write: { x, value in
                    intermediate[start + x] = value
                })
            }
            for x in outputX {
                let column = x - outputX.lowerBound
                let start = targetBytes.advanced(by: outputY.lowerBound * target.bytesPerRow + x * 4)
                vertical.convolve(read: { y in
                    intermediate[(y - inputY.lowerBound) * rowWidth + column]
                }, write: { y, value in
                    let pixel = start.advanced(by: y * target.bytesPerRow)
                    for channel in 0..<4 { pixel[channel] = UInt8(clamping: Int(value[channel].rounded())) }
                })
            }
            guard let filtered = target.makeImage() else { return nil }
            if output == region { return filtered }
            return render(in: output) { draw(filtered, in: $0) }
        }

        /**
         * @brief 使用 `vImageBoxConvolve_ARGB8888` 对整幅画布执行三遍盒式近似高斯模糊。
         *
         * @param image 输入位图图像。
         * @param deviation 局部坐标系下的水平与垂直模糊标准差。
         * @return 模糊后的位图图像；无需模糊时直接返回原图。
         */
        func blur(_ image: CGImage?, deviation: CGSize) -> CGImage? {
            guard let image else { return nil }
            // The drop shadow and CSS blur operate on the full filter canvas.
            let horizontal = Self.blurBoxWidths(deviation.width * scaleX)
            let vertical = Self.blurBoxWidths(deviation.height * scaleY)
            guard zip(horizontal, vertical).contains(where: { $0 > 1 || $1 > 1 }) else { return image }
            guard let first = bitmap(), let second = bitmap(), let firstData = first.data, let secondData = second.data else { return nil }
            first.draw(image, in: pixels)
            var input = vImage_Buffer(data: firstData, height: vImagePixelCount(height),
                                      width: vImagePixelCount(width), rowBytes: first.bytesPerRow)
            var output = vImage_Buffer(data: secondData, height: vImagePixelCount(height),
                                       width: vImagePixelCount(width), rowBytes: second.bytesPerRow)
            let transparent: [UInt8] = [0, 0, 0, 0]
            for (x, y) in zip(horizontal, vertical) {
                guard x > 1 || y > 1 else { continue }
                let error = vImageBoxConvolve_ARGB8888(&input, &output, nil, 0, 0, UInt32(y), UInt32(x),
                                                       transparent, vImage_Flags(kvImageBackgroundColorFill))
                guard error == kvImageNoError else { return nil }
                swap(&input, &output)
            }
            return (input.data == firstData ? first : second).makeImage()
        }
    }

    /// @brief 当前章节对应的主 SVG 解析作用域。
    private let scope: EBookSVGResources.Scope
    /// @brief 可选的跨文档 SVG 资源管理器。
    private let resources: EBookSVGResources?
    /// @brief 已解析 `<filter>` 引用到查找结果的缓存表。
    private var definitions: [EBookReference: Lookup] = [:]

    /**
     * @brief 初始化当前章节的 SVG/CSS 滤镜解析器。
     *
     * @param chapter 当前章节文档模型。
     * @param css 章节样式表。
     * @param children 预构建的 DOM 元素路径到子节点列表的映射。
     * @param resources 可选的跨文档 SVG 资源解析器。
     */
    init(chapter: EBookChapter, css: EBookCSS, children: [[Int]: [Element]], resources: EBookSVGResources? = nil) {
        scope = .init(chapter: chapter, css: css, children: children)
        self.resources = resources
    }

    /**
     * @brief 判断给定的 `filter` 属性值是否声明了非 `none` 的滤镜。
     *
     * @param value CSS/SVG `filter` 属性原始值。
     * @return 属性存在且去除空白后不为 `none` 时返回 `true`。
     */
    static func usesFilter(_ value: String?) -> Bool {
        value.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() != "none" } ?? false
    }

    /**
     * @brief 检查给定的 `filter` 属性值是否可被当前滤镜引擎完整解析和支持。
     *
     * @param value CSS/SVG `filter` 属性原始值。
     * @return 未启用滤镜或滤镜链全部受支持时返回 `true`。
     */
    func supports(_ value: String?) -> Bool {
        !Self.usesFilter(value) || effects(value, em: 16, color: nil) != nil
    }

    /**
     * @brief 判断给定的 `filter` 属性值是否会产生至少一个实际生效的滤镜操作。
     *
     * @param value CSS/SVG `filter` 属性原始值。
     * @return 解析结果非空且不存在缺失引用导致整体失效时返回 `true`。
     */
    func applies(_ value: String?) -> Bool {
        effects(value, em: 16, color: nil)?.isEmpty == false
    }

    /**
     * @brief 为目标元素构建可执行的滤镜渲染计划。
     *
     * @param value CSS/SVG `filter` 属性值。
     * @param bounds 目标元素的对象包围盒（用于 `objectBoundingBox` 单位计算）。
     * @param ink 可选的实际墨迹包围盒；为 `nil` 时回退到 `bounds`。
     * @param viewport 当前 SVG/页面视口尺寸。
     * @param transform 从元素局部坐标系到页面坐标系的仿射变换。
     * @param clip 页面坐标系下的可见裁剪区域。
     * @param em 当前字体字号（用于解析 CSS 滤镜中的 `em` 长度）。
     * @param color 当前元素的 `currentColor`（用于解析 `drop-shadow` 颜色）。
     * @param loadImage 加载 `feImage` 引用内容的回调。
     * @return 滤镜链有效且非空时返回 `Plan`，否则返回 `nil`。
     * @throws 当 `loadImage` 加载外部资源失败时重新抛出错误。
     */
    func plan(for value: String?, bounds: CGRect, ink: CGRect? = nil, viewport: CGSize,
              transform: CGAffineTransform, clip: CGRect, em: CGFloat = 16, color: CGColor? = nil,
              loadImage: LoadImage) throws -> Plan? {
        guard let effects = effects(value, em: em, color: color), !effects.isEmpty else { return nil }
        var previous = ink ?? bounds
        var passes: [Plan.Pass] = []
        for effect in effects {
            let pass: Plan.Pass
            switch effect {
            case .reference(let filter):
                pass = try Self.pass(for: filter, bounds: bounds, viewport: viewport, loadImage: loadImage)
            case .function(let operation):
                let region = Self.functionBounds(operation, input: previous)
                let step = Plan.Step(operation: operation, inputs: [.graphic], linearRGB: false, artwork: nil) { _ in region }
                pass = Plan.Pass(region: region, steps: [step], linearRGB: false)
            }
            previous = pass.region
            passes.append(pass)
        }
        let region = passes.reduce(CGRect.null) { $0.union($1.region) }
        let determinant = transform.a * transform.d - transform.b * transform.c
        let valid = !previous.isEmpty && determinant.isFinite && determinant != 0
        let output = valid ? previous.applying(transform).intersection(clip) : .null
        return Plan(region: region, transform: transform, passes: passes, bounds: output)
    }

    /**
     * @brief 将单个已解析的 SVG `<filter>` 定义实例化为绑定几何尺寸的执行阶段。
     *
     * @param filter SVG `<filter>` 解析定义。
     * @param bounds 目标元素的对象包围盒。
     * @param viewport 当前渲染视口尺寸。
     * @param loadImage 用于预加载 `feImage` 图元内容的回调。
     * @return 构建完成的 `Plan.Pass`。
     * @throws 当 `loadImage` 抛出错误时向外传递。
     */
    private static func pass(for filter: Definition, bounds: CGRect, viewport: CGSize,
                             loadImage: LoadImage) throws -> Plan.Pass {
        let sheet = CGRect(origin: .zero, size: viewport)
        let basis = filter.units == .objectBoundingBox ? bounds : sheet
        let defaultRegion = basis.insetBy(dx: -0.1 * basis.width, dy: -0.1 * basis.height)
        let region = basis.isEmpty ? .null : filter.region.resolve(in: basis, units: filter.units, defaults: defaultRegion)
        let primitiveBasis = filter.primitiveUnits == .objectBoundingBox ? bounds : sheet
        func dimensions(_ size: CGSize) -> CGSize {
            guard filter.primitiveUnits == .objectBoundingBox else { return size }
            guard !bounds.isNull else { return .zero }
            return CGSize(width: size.width * bounds.width, height: size.height * bounds.height)
        }
        let steps = try filter.primitives.map { item -> Plan.Step in
            let stepRegion: (CGRect) -> CGRect = {
                item.region.resolve(in: primitiveBasis.isNull ? .zero : primitiveBasis,
                                    units: filter.primitiveUnits, defaults: $0)
            }
            let operation: Operation
            switch item.operation {
            case .blur(let size): operation = .blur(dimensions(size))
            case let .gaussianBlur(size, edge): operation = .gaussianBlur(dimensions(size), edge)
            case .convolution(var kernel):
                kernel.spacing = kernel.spacing.map(dimensions)
                operation = .convolution(kernel)
            case .lighting(var light):
                if filter.primitiveUnits == .objectBoundingBox { light.objectBounds = bounds }
                operation = .lighting(light)
            case let .morphology(radius, dilates):
                operation = .morphology(radius: dimensions(radius), dilates: dilates)
            case let .displacement(scale, horizontal, vertical):
                operation = .displacement(scale: dimensions(scale), horizontal: horizontal, vertical: vertical)
            case .turbulence(var noise):
                if filter.primitiveUnits == .objectBoundingBox {
                    noise.frequency = bounds.isEmpty ? .zero
                        : CGSize(width: noise.frequency.width / bounds.width, height: noise.frequency.height / bounds.height)
                    noise.origin = bounds.isNull ? .zero : bounds.origin
                }
                operation = .turbulence(noise)
            case .offset(let size): operation = .offset(dimensions(size))
            case let .shadow(offset, deviation, color):
                operation = .shadow(offset: dimensions(offset), deviation: dimensions(deviation), color: color)
            default: operation = item.operation
            }
            let artwork: ImageArtwork?
            if case .image(let reference?) = operation, !region.isEmpty, !primitiveBasis.isEmpty {
                let frame = stepRegion(region)
                if frame.intersects(region) {
                    let usesBounds = filter.primitiveUnits == .objectBoundingBox
                    let imageViewport = usesBounds ? CGSize(width: 1, height: 1) : viewport
                    let map = usesBounds ? CGAffineTransform(a: bounds.width, b: 0, c: 0, d: bounds.height,
                                                              tx: bounds.minX, ty: bounds.minY) : .identity
                    artwork = try loadImage(reference, frame, imageViewport, map)
                } else { artwork = nil }
            } else {
                artwork = nil
            }
            return Plan.Step(operation: operation, inputs: item.inputs, linearRGB: item.linearRGB, artwork: artwork, region: stepRegion)
        }
        return Plan.Pass(region: region, steps: steps, linearRGB: filter.linearRGB)
    }

    /**
     * @brief 计算单个 CSS 滤镜函数操作在给定输入边界上的输出扩展区域。
     *
     * @param operation CSS 滤镜函数对应的内部操作。
     * @param input 前一阶段输出的局部坐标矩形。
     * @return 考虑模糊半径或投影偏移后的输出区域矩形。
     */
    private static func functionBounds(_ operation: Operation, input: CGRect) -> CGRect {
        guard !input.isEmpty else { return .null }
        switch operation {
        case .blur(let deviation):
            return input.insetBy(dx: -3 * deviation.width, dy: -3 * deviation.height)
        case let .shadow(offset, deviation, _):
            let shadow = input.offsetBy(dx: offset.width, dy: offset.height)
                .insetBy(dx: -3 * deviation.width, dy: -3 * deviation.height)
            return input.union(shadow)
        default:
            return input
        }
    }

    /**
     * @brief 将 `filter` 属性字符串按顺序解析为 SVG 引用与 CSS 滤镜函数混合列表。
     *
     * @param value `filter` 属性原始值。
     * @param em 当前字体字号。
     * @param color 当前元素的 `currentColor`。
     * @return 成功时返回效果列表（若存在缺失的 `<filter>` 引用则按规范返回空数组以禁用滤镜）；
     *         若语法非法、包含不支持的滤镜或超出步骤上限则返回 `nil`。
     */
    private func effects(_ value: String?, em: CGFloat, color: CGColor?) -> [Effect]? {
        guard let value, Self.usesFilter(value) else { return [] }
        guard value.utf8.count <= 16_384 else { return nil }
        var remaining = value.drop(while: \.isWhitespace)
        var count = 0
        var effects: [Effect] = []
        var missingReference = false
        var work = 0
        while !remaining.isEmpty {
            count += 1
            guard count <= 16 else { return nil }
            if let address = EBookCSS.address(in: remaining) {
                switch definition(address.url) {
                case .missing:
                    missingReference = true
                case .unsupported:
                    return nil
                case .definition(let filter):
                    effects.append(.reference(filter))
                    work += max(1, filter.primitives.count)
                }
                remaining = address.rest
            } else {
                guard let function = EBookCSS.filterFunction(in: remaining),
                      let operation = Self.cssOperation(function.name, arguments: function.arguments, em: em, color: color) else { return nil }
                effects.append(.function(operation))
                work += 1
                remaining = function.rest
            }
            guard work <= 64 else { return nil }
            remaining = remaining.drop(while: \.isWhitespace)
        }
        return missingReference ? [] : effects
    }

    /**
     * @brief 将单个 CSS 滤镜函数（如 `blur`、`drop-shadow`、`contrast`、`sepia` 等）转换为内部操作。
     *
     * @param name 小写 CSS 滤镜函数名。
     * @param arguments 函数括号内的参数子串。
     * @param em 当前字体字号。
     * @param color 当前元素的 `currentColor`。
     * @return 对应的 `Operation`；函数名不受支持或参数非法时返回 `nil`。
     */
    private static func cssOperation(_ name: String, arguments: Substring, em: CGFloat, color: CGColor?) -> Operation? {
        let argument = arguments.trimmingCharacters(in: .whitespacesAndNewlines)
        switch name {
        case "blur":
            guard let radius = argument.isEmpty ? 0 : cssLength(argument, em: em), radius >= 0 else { return nil }
            return .blur(CGSize(width: radius, height: radius))
        case "drop-shadow":
            return cssShadow(arguments, em: em, color: color)
        case "opacity":
            let amount = argument.isEmpty ? 1 : EBookCSSMeasurement.numberOrPercentage(argument, nonnegative: true)
            guard let amount else { return nil }
            return .transfer([.identity, .identity, .identity, .linear(slope: Float(min(1, amount)), intercept: 0)])
        case "hue-rotate":
            guard let angle = cssDegrees(argument) else { return nil }
            return colorMatrix(["type": "hueRotate", "values": String(Double(angle))])
        default:
            let percentage = argument.hasSuffix("%")
            let digits = percentage ? String(argument.dropLast()) : argument
            guard let parsed = argument.isEmpty ? 1 : number(digits), parsed >= 0 else { return nil }
            let amount = Float(parsed / (percentage ? 100 : 1))
            switch name {
            case "brightness":
                return rgbTransfer(slope: amount, intercept: 0)
            case "contrast":
                return rgbTransfer(slope: amount, intercept: (1 - amount) / 2)
            case "invert":
                let fraction = min(1, amount)
                return rgbTransfer(slope: 1 - 2 * fraction, intercept: fraction)
            case "grayscale":
                let luma: SIMD4<Float> = SIMD4(0.2126, 0.7152, 0.0722, 0)
                return cssMatrix(red: luma, green: luma, blue: luma, amount: min(1, amount))
            case "sepia":
                return cssMatrix(red: SIMD4(0.393, 0.769, 0.189, 0), green: SIMD4(0.349, 0.686, 0.168, 0),
                                 blue: SIMD4(0.272, 0.534, 0.131, 0), amount: min(1, amount))
            case "saturate":
                return colorMatrix(["type": "saturate", "values": String(amount)])
            default:
                return nil
            }
        }
    }

    /**
     * @brief 构造对 RGB 三通道应用相同线性传递函数且保持 Alpha 不变的 `.transfer` 操作。
     *
     * @param slope 线性变换斜率。
     * @param intercept 线性变换截距。
     * @return 对应的四通道 `.transfer` 操作。
     */
    private static func rgbTransfer(slope: Float, intercept: Float) -> Operation {
        let transfer = Transfer.linear(slope: slope, intercept: intercept)
        return .transfer([transfer, transfer, transfer, .identity])
    }

    /**
     * @brief 按给定强度在单位矩阵与目标 RGB 色彩矩阵之间线性插值构造 `.colorMatrix` 操作。
     *
     * @param red 目标矩阵的红通道系数行。
     * @param green 目标矩阵的绿通道系数行。
     * @param blue 目标矩阵的蓝通道系数行。
     * @param amount 插值权重（0 表示恒等，1 表示完全应用目标矩阵）。
     * @return 插值后的 `.colorMatrix` 操作。
     */
    private static func cssMatrix(red: SIMD4<Float>, green: SIMD4<Float>, blue: SIMD4<Float>, amount: Float) -> Operation {
        let useInput = 1 - amount
        let rows = [red * amount + SIMD4(useInput, 0, 0, 0), green * amount + SIMD4(0, useInput, 0, 0),
                    blue * amount + SIMD4(0, 0, useInput, 0), SIMD4<Float>(0, 0, 0, 1)]
        return .colorMatrix(simd_float4x4(rows: rows), bias: .zero)
    }

    /**
     * @brief 解析 CSS 滤镜参数中的绝对或字体相对长度值（换算为 CSS 像素）。
     *
     * @param source 长度字符串（如 `"4px"`、`"0.5em"`、`"0"`）。
     * @param em 当前字体字号。
     * @return 换算后的 CSS 像素长度；格式无效或越界时返回 `nil`。
     */
    private static func cssLength(_ source: String, em: CGFloat) -> CGFloat? {
        if number(source) == 0 { return 0 }
        let lower = source.lowercased()
        let units: [(String, CGFloat)] = [("rem", 16), ("em", em), ("px", 1), ("pt", 4.0 / 3), ("pc", 16),
                                         ("in", 96), ("cm", 96 / 2.54), ("mm", 96 / 25.4), ("q", 96 / 101.6)]
        guard let unit = units.first(where: { lower.hasSuffix($0.0) }),
              let magnitude = number(String(lower.dropLast(unit.0.count))) else { return nil }
        let length = magnitude * unit.1
        return length.isFinite && abs(length) <= 32_768 ? length : nil
    }

    /**
     * @brief 解析 CSS 角度值（`deg`/`grad`/`rad`/`turn`）并规范化为角度制度数。
     *
     * @param source 角度参数字符串；空字符串或 `0` 返回 `0`。
     * @return 模 360 度后的角度值；语法无效时返回 `nil`。
     */
    private static func cssDegrees(_ source: String) -> CGFloat? {
        if source.isEmpty || number(source) == 0 { return 0 }
        let lower = source.lowercased()
        let units: [(String, CGFloat)] = [("grad", 0.9), ("rad", 180 / .pi), ("deg", 1), ("turn", 360)]
        guard let unit = units.first(where: { lower.hasSuffix($0.0) }),
              let magnitude = number(String(lower.dropLast(unit.0.count))) else { return nil }
        return (magnitude * unit.1).truncatingRemainder(dividingBy: 360)
    }

    /**
     * @brief 解析 CSS `drop-shadow()` 函数的偏移量、可选模糊半径及阴影颜色。
     *
     * @param source 函数参数子串。
     * @param em 当前字体字号。
     * @param color 当前元素的 `currentColor`；为 `nil` 时默认不透明黑色。
     * @return 解析成功时返回 `.shadow` 操作，否则返回 `nil`。
     */
    private static func cssShadow(_ source: Substring, em: CGFloat, color: CGColor?) -> Operation? {
        let current = color ?? CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 1)
        var lengths: [CGFloat] = []
        var paint: CGColor?
        for word in EBookCSS.words(in: source) {
            let token = String(word)
            if let length = cssLength(token, em: em) {
                lengths.append(length)
            } else if paint == nil {
                paint = EBookCSSColor.isCurrent(token) ? current : EBookCSSColor.resolve(token)
                guard paint != nil else { return nil }
            } else { return nil }
        }
        guard (2...3).contains(lengths.count) else { return nil }
        let radius = lengths.count == 3 ? lengths[2] : 0
        guard radius >= 0 else { return nil }
        return .shadow(offset: CGSize(width: lengths[0], height: lengths[1]),
                       deviation: CGSize(width: radius, height: radius), color: paint ?? current)
    }

    /**
     * @brief 按完整引用在当前章节或外部 SVG 文档中定位目标 `<filter>` 元素。
     *
     * @param reference 包含文档路径与片段 ID 的资源引用。
     * @return 找到合法 SVG `<filter>` 元素时返回其所属作用域与元素，否则返回 `nil`。
     */
    private func filter(at reference: EBookReference) -> (EBookSVGResources.Scope, Element)? {
        let origin: EBookSVGResources.Scope
        if reference.path == scope.chapter.reference.path {
            origin = scope
        } else {
            guard let document = try? resources?.document(for: reference) else { return nil }
            origin = document.scope
        }
        guard let fragment = reference.fragment, let element = origin.chapter.element(withFragment: fragment),
              element.name == "filter", element.namespace == EBookMarkup.svgNamespace else { return nil }
        return (origin, element)
    }

    /**
     * @brief 查找并缓存指定 URL 字符串对应的 `<filter>` 解析状态。
     *
     * @param address CSS `url(...)` 中的目标地址字符串。
     * @return 查找状态（缺失、不受支持或已解析定义）。
     */
    private func definition(_ address: String) -> Lookup {
        guard let reference = EBookReference(href: address, from: scope.chapter.reference.path),
              reference.fragment != nil else { return .missing }
        if let cached = definitions[reference] { return cached }
        let result = resolve(reference)
        if !Task.isCancelled { definitions[reference] = result }
        return result
    }

    /**
     * @brief 展开 `<filter>` 的 `href` 模板继承链，合并区域/单位属性并解析图元序列。
     *
     * @param reference 起始 `<filter>` 元素引用。
     * @return 解析结果（`.missing`、`.unsupported` 或 `.definition`）。
     */
    private func resolve(_ reference: EBookReference) -> Lookup {
        guard let (origin, root) = filter(at: reference) else { return .missing }
        var current = reference
        var scope = origin
        var element = root
        var primitiveSource: (scope: EBookSVGResources.Scope, element: Element)?
        var attributes: [String: String] = [:]
        var visited: Set<EBookReference> = []
        let lengths = ["x", "y", "width", "height"]
        while true {
            guard !Task.isCancelled, visited.count < 16, visited.insert(current).inserted else { return .missing }
            let properties = scope.properties(of: element)
            for key in lengths where attributes[key] == nil { attributes[key] = properties[key] }
            for key in ["filterUnits", "primitiveUnits"] where attributes[key] == nil {
                attributes[key] = element.attributes[key] ?? element.attributes[key.lowercased()]
            }
            if primitiveSource == nil, scope.children[element.path, default: []].contains(where: { !Self.descriptive($0) }) {
                primitiveSource = (scope, element)
            }
            guard let href = element.attributes["href"] else { break }
            guard let next = EBookReference(href: href, from: current.path),
                  current.path == self.scope.chapter.reference.path || next.path == current.path,
                  let (nextScope, nextFilter) = self.filter(at: next) else { return .missing }
            current = next
            scope = nextScope
            element = nextFilter
        }
        let source = primitiveSource ?? (origin, root)
        guard let definition = parse(source.element, in: source.scope, attributes: attributes) else { return .unsupported }
        return .definition(definition)
    }

    /**
     * @brief 解析单个 `<filter>` 元素及其所有子滤镜图元节点。
     *
     * @param element 包含滤镜图元子节点的 `<filter>` DOM 元素。
     * @param scope 该元素所属的文档作用域。
     * @param attributes 沿 `href` 继承链合并后的滤镜区域与单位属性表。
     * @return 所有属性与图元均受支持时返回 `Definition`，否则返回 `nil`。
     */
    private func parse(_ element: Element, in scope: EBookSVGResources.Scope, attributes: [String: String]) -> Definition? {
        var style = scope.properties(of: element)
        for key in ["color-interpolation-filters", "color"]
            where style[key] == nil || style[key] == "inherit" || EBookCSSColor.isCurrent(style[key]) {
            style[key] = (0..<element.path.count).reversed().lazy
                .compactMap { scope.chapter.element(at: Array(element.path.prefix($0))) }
                .compactMap { scope.properties(of: $0)[key] }
                .first { $0 != "inherit" && !EBookCSSColor.isCurrent($0) }
        }
        guard let units = Units(rawValue: attributes["filterUnits"] ?? "objectBoundingBox"),
              let primitiveUnits = Units(rawValue: attributes["primitiveUnits"] ?? "userSpaceOnUse"),
              let region = Region(attributes, units: units) else { return nil }

        var primitives: [Primitive] = []
        var names: [String: Int] = [:]
        let colorSpace = style["color-interpolation-filters"] ?? "linearRGB"
        guard ["linearRGB", "sRGB", "auto"].contains(colorSpace) else { return nil }
        func input(_ name: String?) -> Input? {
            let name = name?.trimmingCharacters(in: .whitespacesAndNewlines)
            switch name {
            case nil: return primitives.isEmpty ? .graphic : .result(primitives.count - 1)
            case "SourceGraphic": return .graphic
            case "SourceAlpha": return .alpha
            default: return name.flatMap { names[$0].map(Input.result) }
            }
        }
        for child in scope.children[element.path, default: []] where !Self.descriptive(child) {
            guard primitives.count < 24, child.namespace == EBookMarkup.svgNamespace else { return nil }
            let values = scope.properties(of: child)
            let stepColorSpace = values["color-interpolation-filters"] ?? "inherit"
            guard let region = Region(values, units: primitiveUnits),
                  ["inherit", "linearRGB", "sRGB", "auto"].contains(stepColorSpace) else { return nil }
            let operation: Operation
            var inputs: [Input]
            let descendants = scope.children[child.path, default: []].filter { !Self.descriptive($0) }
            if child.name == "feflood" {
                guard let color = Self.floodColor(values, inherited: style) else { return nil }
                operation = .flood(color)
                inputs = []
            } else if child.name == "feimage" {
                let href = child.attributes["href"]?.trimmingCharacters(in: .whitespacesAndNewlines)
                let aspect = values["preserveAspectRatio"] ?? values["preserveaspectratio"]
                let reference = href.flatMap { value in
                    value.isEmpty || value.utf8.count > 8192 ? nil : ImageReference(href: value, origin: scope, aspectRatio: aspect)
                }
                operation = .image(reference)
                inputs = []
            } else if child.name == "feturbulence" {
                guard let noise = Self.noise(values) else { return nil }
                operation = .turbulence(noise)
                inputs = []
            } else if child.name == "femerge" {
                guard descendants.count <= 24, descendants.allSatisfy({
                    $0.name == "femergenode" && scope.children[$0.path, default: []].allSatisfy(Self.descriptive)
                }) else { return nil }
                inputs = descendants.compactMap { input(scope.properties(of: $0)["in"]) }
                guard inputs.count == descendants.count else { return nil }
                operation = .merge
            } else {
                guard let source = input(values["in"]) else { return nil }
                inputs = [source]
                switch child.name {
                case "feconvolvematrix":
                    operation = Self.convolution(values)
                case "fediffuselighting", "fespecularlighting":
                    guard let light = Self.lighting(values, inherited: style, specular: child.name == "fespecularlighting",
                                                    descendants: descendants, in: scope) else { return nil }
                    operation = .lighting(light)
                case "fetile":
                    operation = .tile
                case "fegaussianblur":
                    guard let edge = RasterEdge(rawValue: values["edgeMode"] ?? values["edgemode"] ?? "none"),
                          let deviation = Self.deviation(values["stdDeviation"] ?? values["stddeviation"], defaultValue: 0) else { return nil }
                    operation = .gaussianBlur(deviation, edge)
                case "femorphology":
                    let mode = values["operator"] ?? "erode"
                    guard mode == "erode" || mode == "dilate",
                          let radius = Self.sizePair(values["radius"], defaultValue: 0) else { return nil }
                    operation = .morphology(radius: radius, dilates: mode == "dilate")
                case "fedisplacementmap":
                    guard let other = input(values["in2"]),
                          let scale = Self.number(values["scale"] ?? "0"),
                          let horizontal = Channel(values["xChannelSelector"] ?? values["xchannelselector"] ?? "A"),
                          let vertical = Channel(values["yChannelSelector"] ?? values["ychannelselector"] ?? "A") else { return nil }
                    inputs.append(other)
                    operation = .displacement(scale: CGSize(width: scale, height: scale), horizontal: horizontal, vertical: vertical)
                case "feoffset":
                    guard let offset = Self.offset(values, defaultValue: 0) else { return nil }
                    operation = .offset(offset)
                case "fecomposite":
                    let modes: [String: CGBlendMode] = ["over": .normal, "in": .sourceIn, "out": .sourceOut,
                                                        "atop": .sourceAtop, "xor": .xor, "lighter": .plusLighter]
                    guard let other = input(values["in2"]) else { return nil }
                    inputs.append(other)
                    let method = values["operator"] ?? "over"
                    if method == "arithmetic" {
                        guard let k = Self.arithmetic(values) else { return nil }
                        operation = .arithmetic(k)
                    } else {
                        guard let mode = modes[method] else { return nil }
                        operation = .composite(mode)
                    }
                case "feblend":
                    guard let other = input(values["in2"]),
                          let mode = EBookCSS.blendMode(values["mode"] ?? "normal") else { return nil }
                    inputs.append(other)
                    operation = .composite(mode)
                case "fecolormatrix":
                    guard let transform = Self.colorMatrix(values) else { return nil }
                    operation = transform
                case "fecomponenttransfer":
                    guard let transfers = componentTransfer(descendants) else { return nil }
                    operation = .transfer(transfers)
                case "fedropshadow":
                    guard let offset = Self.offset(values, defaultValue: 2),
                          let deviation = Self.deviation(values["stdDeviation"] ?? values["stddeviation"], defaultValue: 2),
                          let color = Self.floodColor(values, inherited: style) else { return nil }
                    operation = .shadow(offset: offset, deviation: deviation, color: color)
                default: return nil
                }
            }
            guard ["femerge", "fecomponenttransfer", "fediffuselighting", "fespecularlighting"].contains(child.name)
                || descendants.isEmpty else { return nil }
            if let result = values["result"]?.trimmingCharacters(in: .whitespacesAndNewlines),
               !result.isEmpty, result != "SourceGraphic", result != "SourceAlpha" { names[result] = primitives.count }
            let effectiveColorSpace = stepColorSpace == "inherit" ? colorSpace : stepColorSpace
            primitives.append(Primitive(operation: operation, inputs: inputs, region: region,
                                        linearRGB: effectiveColorSpace != "sRGB"))
        }
        return Definition(units: units, primitiveUnits: primitiveUnits, region: region, primitives: primitives, linearRGB: colorSpace != "sRGB")
    }

    /**
     * @brief 解析 `feComposite` 算术模式所需的四个系数 `(k1, k2, k3, k4)`。
     *
     * @param values 图元属性字典。
     * @return 四个合法浮点系数组成的 `SIMD4<Float>`，解析失败时返回 `nil`。
     */
    private static func arithmetic(_ values: [String: String]) -> SIMD4<Float>? {
        let terms = ["k1", "k2", "k3", "k4"].compactMap { number(values[$0] ?? "0").map(Float.init) }
        guard terms.count == 4 else { return nil }
        return SIMD4(terms[0], terms[1], terms[2], terms[3])
    }

    /**
     * @brief 解析 `feConvolveMatrix` 图元属性，生成卷积操作或在参数无效时回退为 `.passthrough`。
     *
     * @param values 图元属性字典。
     * @return 解析后的 `.convolution` 操作或 `.passthrough`。
     */
    private static func convolution(_ values: [String: String]) -> Operation {
        guard let order = sizePair(values["order"], defaultValue: 3),
              (1...256).contains(order.width), (1...256).contains(order.height) else { return .passthrough }
        let columns = Int(order.width), rows = Int(order.height)
        let count = columns * rows
        func target(_ name: String, _ count: Int) -> Int? {
            guard let value = values[name] ?? values[name.lowercased()] else { return count / 2 }
            return Int(value.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { (0..<count).contains($0) ? $0 : nil }
        }
        let preserve = values["preserveAlpha"] ?? values["preservealpha"] ?? "false"
        guard count <= 256, let matrix = numbers(values["kernelMatrix"] ?? values["kernelmatrix"], limit: count),
              matrix.count == count, let targetX = target("targetX", columns), let targetY = target("targetY", rows),
              let edge = RasterEdge(rawValue: values["edgeMode"] ?? values["edgemode"] ?? "duplicate"),
              let bias = number(values["bias"] ?? "0"), let divisor = number(values["divisor"] ?? "0"),
              preserve == "true" || preserve == "false" else { return .passthrough }
        let sum = matrix.reduce(0, +)
        let denominator = divisor == 0 ? (sum == 0 ? 1 : sum) : Float(divisor)
        // Applying the authored matrix as a convolution reverses both its rows and columns.
        let taps: [Convolution.Tap] = matrix.reversed().enumerated().compactMap { index, coefficient in
            coefficient == 0 ? nil : .init(column: index % columns, row: index / columns, weight: coefficient / denominator)
        }
        guard taps.allSatisfy({ $0.weight.isFinite }) else { return .passthrough }
        let size = sizePair(values["kernelUnitLength"] ?? values["kernelunitlength"], defaultValue: 0)
        let spacing = size.flatMap { $0.width > 0 && $0.height > 0 ? $0 : nil }
        return .convolution(.init(columns: columns, rows: rows, targetX: targetX, targetY: targetY, taps: taps,
                                  bias: Float(bias), edge: edge, preserveAlpha: preserve == "true", spacing: spacing))
    }

    /**
     * @brief 解析 `feDiffuseLighting` 或 `feSpecularLighting` 图元属性及其唯一光源子元素。
     *
     * @param values 光照图元属性字典。
     * @param inherited 从祖先继承的样式属性（含 `lighting-color` 与 `color`）。
     * @param specular 为 `true` 表示镜面光照，为 `false` 表示漫反射光照。
     * @param descendants 过滤掉描述性节点后的子元素列表（必须恰好包含一个光源节点）。
     * @param scope 元素所属的文档作用域。
     * @return 解析成功时返回 `Lighting` 配置，否则返回 `nil`。
     */
    private static func lighting(_ values: [String: String], inherited: [String: String], specular: Bool,
                                 descendants: [Element], in scope: EBookSVGResources.Scope) -> Lighting? {
        let constantKey = specular ? "specularConstant" : "diffuseConstant"
        guard descendants.count == 1, let node = descendants.first, node.namespace == EBookMarkup.svgNamespace,
              scope.children[node.path, default: []].allSatisfy(Self.descriptive),
              let surface = number(values["surfaceScale"] ?? values["surfacescale"] ?? "1"),
              let constant = number(values[constantKey] ?? values[constantKey.lowercased()] ?? "1"), constant >= 0
        else { return nil }
        let exponent: Double?
        if specular {
            guard let value = number(values["specularExponent"] ?? values["specularexponent"] ?? "1") else { return nil }
            exponent = min(128, max(1, Double(value)))
        } else {
            exponent = nil
        }
        let spacing: CGSize?
        if let length = values["kernelUnitLength"] ?? values["kernelunitlength"] {
            guard let size = sizePair(length, defaultValue: 0) else { return nil }
            spacing = size.width > 0 && size.height > 0 ? size : nil
        } else {
            spacing = nil
        }
        var paint = values["lighting-color"] ?? "white"
        if paint == "inherit" { paint = inherited["lighting-color"] ?? "white" }
        let color = EBookCSSColor.isCurrent(paint)
            ? EBookCSSColor.resolve(values["color"]) ?? EBookCSSColor.resolve(inherited["color"]) ?? CGColor(gray: 0, alpha: 1)
            : EBookCSSColor.resolve(paint)
        guard let color, let source = lightSource(node) else { return nil }
        return Lighting(source: source, color: color, surfaceScale: Double(surface), constant: Double(constant),
                        specularExponent: exponent, spacing: spacing)
    }

    /**
     * @brief 解析光照图元内的光源子元素（`feDistantLight`/`fePointLight`/`feSpotLight`）。
     *
     * @param node 光源 DOM 元素。
     * @return 对应的 `Lighting.Source`，标签或数值非法时返回 `nil`。
     */
    private static func lightSource(_ node: Element) -> Lighting.Source? {
        let values = node.attributes
        func component(_ key: String, default fallback: String = "0") -> Double? {
            number(values[key] ?? values[key.lowercased()] ?? fallback).map { Double($0) }
        }
        if node.name == "fedistantlight" {
            guard let azimuth = component("azimuth"), let elevation = component("elevation") else { return nil }
            let a = azimuth * Double.pi / 180
            let e = elevation * Double.pi / 180
            return .distant(SIMD3(cos(a) * cos(e), sin(a) * cos(e), sin(e)))
        }
        guard let x = component("x"), let y = component("y"), let z = component("z") else { return nil }
        let position = SIMD3(x, y, z)
        if node.name == "fepointlight" { return .point(position) }
        guard node.name == "fespotlight",
              let targetX = component("pointsAtX"), let targetY = component("pointsAtY"), let targetZ = component("pointsAtZ"),
              let exponent = component("specularExponent", default: "1"),
              let angle = component("limitingConeAngle", default: "90") else { return nil }
        let axis = Lighting.normalized(SIMD3(targetX, targetY, targetZ) - position)
        return .spot(position: position, axis: axis, exponent: min(128, max(0, exponent)),
                     cutoff: cos(min(90, max(0, angle)) * Double.pi / 180))
    }

    /**
     * @brief 解析 `feColorMatrix` 图元属性并构造对应的 4x4 色彩矩阵与偏移向量操作。
     *
     * @param properties 图元属性字典（含 `type` 与 `values`）。
     * @return 解析得到的 `.colorMatrix` 操作；类型不受支持或数值列表非法时返回 `nil`。
     */
    private static func colorMatrix(_ properties: [String: String]) -> Operation? {
        let type = properties["type"] ?? "matrix"
        if type == "luminanceToAlpha" {
            let weights: SIMD4<Float> = SIMD4(0.2126, 0.7152, 0.0722, 0)
            return .colorMatrix(simd_float4x4(rows: [.zero, .zero, .zero, weights]), bias: .zero)
        }
        guard let values = numbers(properties["values"], limit: 256) else { return nil }
        let identity: Operation = .colorMatrix(matrix_identity_float4x4, bias: .zero)
        if type == "matrix" {
            guard values.count == 20 else { return identity }
            func row(at index: Int) -> SIMD4<Float> {
                SIMD4(values[index], values[index + 1], values[index + 2], values[index + 3])
            }
            let matrix = simd_float4x4(rows: [row(at: 0), row(at: 5), row(at: 10), row(at: 15)])
            return .colorMatrix(matrix, bias: SIMD4(values[4], values[9], values[14], values[19]))
        }
        let red: SIMD4<Float> = SIMD4(1, 0, 0, 0)
        let green: SIMD4<Float> = SIMD4(0, 1, 0, 0)
        let blue: SIMD4<Float> = SIMD4(0, 0, 1, 0)
        let alpha: SIMD4<Float> = SIMD4(0, 0, 0, 1)
        let luminance: SIMD4<Float> = SIMD4(0.213, 0.715, 0.072, 0)
        switch type {
        case "saturate":
            guard values.count == 1 else { return identity }
            let amount = values[0]
            let constant = luminance * (1 - amount)
            return .colorMatrix(simd_float4x4(rows: [constant + red * amount, constant + green * amount,
                                                    constant + blue * amount, alpha]), bias: .zero)
        case "hueRotate", "huerotate":
            guard values.count == 1 else { return identity }
            let angle = values[0].truncatingRemainder(dividingBy: 360) * .pi / 180
            let cosine = cos(angle)
            let sine = sin(angle)
            let constant = luminance * (1 - cosine)
            // The sine terms rotate on the luminance plane in the SVG hue matrix.
            let r = constant + red * cosine + SIMD4(-0.213, -0.715, 0.928, 0) * sine
            let g = constant + green * cosine + SIMD4(0.143, 0.140, -0.283, 0) * sine
            let b = constant + blue * cosine + SIMD4(-0.787, 0.715, 0.072, 0) * sine
            return .colorMatrix(simd_float4x4(rows: [r, g, b, alpha]), bias: .zero)
        default:
            return nil
        }
    }

    /**
     * @brief 解析 `feComponentTransfer` 下的通道函数子元素（`feFuncR`/`G`/`B`/`A`）。
     *
     * @param children 过滤掉描述性节点后的子元素列表。
     * @return 长度为 4（依次对应 R、G、B、A）的传递函数数组；存在非法子元素时返回 `nil`。
     */
    private func componentTransfer(_ children: [Element]) -> [Transfer]? {
        let channelForName = ["fefuncr": 0, "fefuncg": 1, "fefuncb": 2, "fefunca": 3]
        var functions = Array(repeating: Transfer.identity, count: 4)
        guard children.count <= 32 else { return nil }
        for child in children {
            guard child.namespace == EBookMarkup.svgNamespace, let channel = channelForName[child.name],
                  scope.children[child.path, default: []].allSatisfy(Self.descriptive),
                  let function = Self.transfer(scope.properties(of: child)) else { return nil }
            functions[channel] = function
        }
        return functions
    }

    /**
     * @brief 解析单个 `feFunc*` 通道传递函数元素的属性。
     *
     * @param values 通道函数元素的属性字典。
     * @return 对应的 `Transfer` 枚举；类型或参数无效时返回 `nil`。
     */
    private static func transfer(_ values: [String: String]) -> Transfer? {
        switch values["type"] ?? "identity" {
        case "identity":
            return .identity
        case "table", "discrete":
            guard let entries = numbers(values["tableValues"] ?? values["tablevalues"], limit: 256) else { return nil }
            guard !entries.isEmpty else { return .identity }
            return values["type"] == "table" ? .table(entries) : .discrete(entries)
        case "linear":
            guard let slope = number(values["slope"] ?? "1"), let intercept = number(values["intercept"] ?? "0") else { return nil }
            return .linear(slope: Float(slope), intercept: Float(intercept))
        case "gamma":
            guard let amplitude = number(values["amplitude"] ?? "1"), let exponent = number(values["exponent"] ?? "1"),
                  let offset = number(values["offset"] ?? "0") else { return nil }
            return .gamma(amplitude: Float(amplitude), exponent: Float(exponent), offset: Float(offset))
        default:
            return nil
        }
    }

    /**
     * @brief 解析以空白或逗号分隔的浮点数列表，并校验总长度及元素数量上限。
     *
     * @param value 属性原始字符串；为 `nil` 时返回空数组。
     * @param limit 允许解析的最大数字个数。
     * @return 解析得到的单精度浮点数组；包含非法数字或超限时返回 `nil`。
     */
    private static func numbers(_ value: String?, limit: Int) -> [Float]? {
        guard let value else { return [] }
        guard value.utf8.count <= 16_384 else { return nil }
        let tokens = value.split(whereSeparator: { $0.isWhitespace || $0 == "," })
        guard tokens.count <= limit else { return nil }
        let values = tokens.compactMap { number(String($0)).map(Float.init) }
        return values.count == tokens.count ? values : nil
    }

    /**
     * @brief 判断子元素是否为 SVG 描述性元数据节点（`title`、`desc`、`metadata`）。
     *
     * @param child 待检查的 DOM 子元素。
     * @return 为描述性节点时返回 `true`。
     */
    private static func descriptive(_ child: Element) -> Bool {
        ["title", "desc", "metadata"].contains(child.name)
    }

    /**
     * @brief 解析有限且绝对值不超过 `32_768` 的 SVG 数值字符串。
     *
     * @param value 待解析的数字字符串。
     * @return 合法的 `CGFloat` 数值，否则返回 `nil`。
     */
    private static func number(_ value: String) -> CGFloat? {
        guard let number = Double(value.trimmingCharacters(in: .whitespacesAndNewlines)),
              number.isFinite, abs(number) <= 32_768 else { return nil }
        return CGFloat(number)
    }

    /**
     * @brief 解析非负的模糊标准差数对（`stdDeviation`）。
     *
     * @param value 属性原始字符串；为 `nil` 时使用默认值。
     * @param defaultValue 属性缺失时的水平与垂直默认标准差。
     * @return 非负标准差 `CGSize`；格式非法或存在负值时返回 `nil`。
     */
    private static func deviation(_ value: String?, defaultValue: CGFloat) -> CGSize? {
        guard let result = sizePair(value, defaultValue: defaultValue), result.width >= 0, result.height >= 0 else { return nil }
        return result
    }

    /**
     * @brief 解析由 1 或 2 个数值组成的 SVG 数对（单值时水平与垂直取同值）。
     *
     * @param value 属性原始字符串；为 `nil` 时使用默认值填充宽和高。
     * @param defaultValue 缺省数值。
     * @return 解析得到的 `CGSize`；元素个数不在 `1...2` 或数值无效时返回 `nil`。
     */
    private static func sizePair(_ value: String?, defaultValue: CGFloat) -> CGSize? {
        guard let value else { return CGSize(width: defaultValue, height: defaultValue) }
        let parts = value.split(whereSeparator: { $0.isWhitespace || $0 == "," })
        guard (1...2).contains(parts.count), let first = parts.first, let last = parts.last,
              let width = number(String(first)), let height = number(String(last)) else { return nil }
        return CGSize(width: width, height: height)
    }

    /**
     * @brief 解析 `dx`/`dy` 二维偏移属性。
     *
     * @param values 图元属性字典。
     * @param defaultValue `dx` 或 `dy` 缺失时使用的默认偏移量。
     * @return 解析得到的偏移 `CGSize`，数值非法时返回 `nil`。
     */
    private static func offset(_ values: [String: String], defaultValue: CGFloat) -> CGSize? {
        guard let width = number(values["dx"] ?? String(Double(defaultValue))),
              let height = number(values["dy"] ?? String(Double(defaultValue))) else { return nil }
        return CGSize(width: width, height: height)
    }

    /**
     * @brief 解析 `feTurbulence` 图元属性并构造噪声生成器实例。
     *
     * @param values 图元属性字典。
     * @return 解析成功时返回 `Noise` 实例，否则返回 `nil`。
     */
    private static func noise(_ values: [String: String]) -> Noise? {
        let type = values["type"] ?? "turbulence"
        let mode = values["stitchTiles"] ?? values["stitchtiles"] ?? "noStitch"
        let octaves = values["numOctaves"] ?? values["numoctaves"] ?? "1"
        guard ["turbulence", "fractalNoise"].contains(type), ["noStitch", "stitch"].contains(mode),
              let frequency = sizePair(values["baseFrequency"] ?? values["basefrequency"], defaultValue: 0),
              frequency.width >= 0, frequency.height >= 0,
              let count = Int(octaves.trimmingCharacters(in: .whitespacesAndNewlines)), count >= 0,
              let value = Double((values["seed"] ?? "0").trimmingCharacters(in: .whitespacesAndNewlines)),
              value.isFinite else { return nil }
        let integer = value.rounded(.towardZero)
        let seed = integer <= 0 ? Int64(integer.truncatingRemainder(dividingBy: 2_147_483_646))
            : Int64(min(2_147_483_646, integer))
        return Noise(frequency: frequency, seed: seed, octaves: count, fractal: type == "fractalNoise", stitches: mode == "stitch")
    }

    /**
     * @brief 解析 `feFlood` 与 `feDropShadow` 的 `flood-color` 与 `flood-opacity` 属性并合并为 `CGColor`。
     *
     * @param values 图元属性字典。
     * @param inherited 从祖先继承的样式属性（含 `color` 与 `flood-opacity`）。
     * @return 乘以最终不透明度后的 `CGColor`；颜色或不透明度非法时返回 `nil`。
     */
    private static func floodColor(_ values: [String: String], inherited: [String: String]) -> CGColor? {
        let paint = values["flood-color"] ?? "black"
        let color = EBookCSSColor.isCurrent(paint)
            ? EBookCSSColor.resolve(values["color"]) ?? EBookCSSColor.resolve(inherited["color"]) ?? CGColor(gray: 0, alpha: 1)
            : EBookCSSColor.resolve(paint)
        let inheritedOpacity = EBookFixedPage.svgOpacity(inherited["flood-opacity"], inheriting: 1) ?? 1
        guard let color, let opacity = EBookFixedPage.svgOpacity(values["flood-opacity"], inheriting: inheritedOpacity)
        else { return nil }
        return color.copy(alpha: color.alpha * opacity)
    }
}
