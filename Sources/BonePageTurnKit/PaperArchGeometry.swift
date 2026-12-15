#if canImport(CoreGraphics)
import CoreGraphics

/// 拱页曲面：书脊固定，指腹压住时书脊到触点的材料弯成一道偏向书脊的屈曲拱，
/// 拱到一定高度后整段绕书脊抬起、越过竖直向翻页方向倒下；松手沿同一路径收尾。
enum PaperArchGeometry {
    private static let maxGridRows = 4
    private static let maxGridColumns = 256
    /// 抬起高度向横向（cross）方向的斜投影斜率；接近 0 时拱起完全不可见，纸张翻动只剩主轴压缩。
    /// 取观察者俯视的常用角度，让拱起的纸面在屏幕上读出“中间隆起”而不是“左右拉伸”。
    private static let crossProjection: CGFloat = 0.55
    struct Sample {
        let source: CGPoint
        let point: CGPoint
        let worldPoint: CGPoint
        let height: CGFloat
    }

    struct Mesh {
        let patches: [PaperCornerPatch]
        let shades: [[CGFloat]]
        let shadow: [PaperCornerShadowVertex]
        let samples: [Sample]
        static let empty = Mesh(patches: [], shades: [], shadow: [], samples: [])
    }

    private struct SurfacePoint {
        let sample: Sample
        let shade: CGFloat
    }
    private struct Key: Hashable {
        let u: CGFloat
        let v: CGFloat
    }

    private static func clamp(_ value: CGFloat, _ lower: CGFloat, _ upper: CGFloat) -> CGFloat {
        min(upper, max(lower, value))
    }

    private static func smooth(_ value: CGFloat) -> CGFloat {
        let t = clamp(value, 0, 1)
        return t * t * (3 - 2 * t)
    }


    private static func axisPoint(_ primary: CGFloat, _ cross: CGFloat, horizontal: Bool) -> CGPoint {
        horizontal ? CGPoint(x: primary, y: cross) : CGPoint(x: cross, y: primary)
    }

    private static func primary(_ point: CGPoint, horizontal: Bool) -> CGFloat {
        horizontal ? point.x : point.y
    }

    private static func cross(_ point: CGPoint, horizontal: Bool) -> CGFloat {
        horizontal ? point.y : point.x
    }

    private static func addCross(_ point: CGPoint, _ offset: CGFloat, horizontal: Bool) -> CGPoint {
        horizontal ? CGPoint(x: point.x, y: point.y + offset)
            : CGPoint(x: point.x + offset, y: point.y)
    }

    /// 把抬起的真实高度按俯视斜角投影到横向：书脊与触点仍与页面贴合，拱峰向观察者一侧鼓出。
    private static func projectHeight(_ point: CGPoint, _ height: CGFloat, horizontal: Bool) -> CGPoint {
        addCross(point, -crossProjection * height, horizontal: horizontal)
    }

    /// 材料三角形到屏幕三角形的仿射映射。
    private static func projection(_ a: CGPoint, _ b: CGPoint, _ c: CGPoint,
                                   onto p: CGPoint, _ q: CGPoint, _ r: CGPoint) -> CGAffineTransform? {
        let u = CGPoint(x: b.x - a.x, y: b.y - a.y)
        let v = CGPoint(x: c.x - a.x, y: c.y - a.y)
        let x = CGPoint(x: q.x - p.x, y: q.y - p.y)
        let y = CGPoint(x: r.x - p.x, y: r.y - p.y)
        let determinant = u.x * v.y - u.y * v.x
        guard determinant.isFinite, abs(determinant) > 1e-12 else { return nil }
        let aa = (x.x * v.y - y.x * u.y) / determinant
        let bb = (x.y * v.y - y.y * u.y) / determinant
        let cc = (y.x * u.x - x.x * v.x) / determinant
        let dd = (y.y * u.x - x.y * v.x) / determinant
        let tx = p.x - aa * a.x - cc * a.y
        let ty = p.y - bb * a.x - dd * a.y
        guard [aa, bb, cc, dd, tx, ty].allSatisfy(\.isFinite) else { return nil }
        return CGAffineTransform(a: aa, b: bb, c: cc, d: dd, tx: tx, ty: ty)
    }

    private static func signedArea(_ points: [CGPoint]) -> CGFloat {
        guard points.count >= 3 else { return 0 }
        let a = points[0], b = points[1], c = points[2]
        return (b.x - a.x) * (c.y - a.y) - (b.y - a.y) * (c.x - a.x)
    }

    /// 回翻时材料页位于原书脊的另一侧；页尺寸仍与原抓取页一致。
    static func materialPage(for drag: PaperCornerDrag, direction: PageTurnDirection) -> CGRect {
        guard direction == .previous else { return drag.page }
        return drag.axis == .horizontal
            ? CGRect(x: drag.canvasSize.width - drag.page.maxX, y: drag.page.minY,
                     width: drag.page.width, height: drag.page.height)
            : CGRect(x: drag.page.minX, y: drag.canvasSize.height - drag.page.maxY,
                     width: drag.page.width, height: drag.page.height)
    }

    /// 保留旧接口供输入限位使用；新拱面不再额外压缩手指的主轴距离。
    static func spreadTurnReach(contact: CGFloat, signedDistance: CGFloat) -> CGFloat {
        guard contact.isFinite, contact > 0 else { return 0 }
        return clamp(signedDistance, -contact, contact)
    }

    private static func flatMesh(for page: CGRect, axis: PageTurnAxis = .horizontal,
                                 reflectionHinge: CGFloat? = nil) -> Mesh {
        guard page.width.isFinite, page.height.isFinite, page.width > 1e-7, page.height > 1e-7 else { return .empty }
        let columnCount = 10, rowCount = 5
        let columns = (0...columnCount).map { page.minX + page.width * CGFloat($0) / CGFloat(columnCount) }
        let rows = (0...rowCount).map { page.minY + page.height * CGFloat($0) / CGFloat(rowCount) }
        let reflection: CGAffineTransform
        if let hinge = reflectionHinge {
            reflection = axis == .horizontal
                ? CGAffineTransform(a: -1, b: 0, c: 0, d: 1, tx: 2 * hinge, ty: 0)
                : CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: 2 * hinge)
        } else {
            reflection = .identity
        }
        func projected(_ point: CGPoint) -> CGPoint { point.applying(reflection) }
        var samples: [Sample] = []
        samples.reserveCapacity((columnCount + 1) * (rowCount + 1))
        for y in rows {
            for x in columns {
                let source = CGPoint(x: x, y: y)
                let point = projected(source)
                samples.append(Sample(source: source, point: point, worldPoint: point, height: 0))
            }
        }
        var patches: [PaperCornerPatch] = []
        var shades: [[CGFloat]] = []
        patches.reserveCapacity(columnCount * rowCount * 2)
        shades.reserveCapacity(columnCount * rowCount * 2)
        for row in 0..<rowCount {
            for column in 0..<columnCount {
                let a = CGPoint(x: columns[column], y: rows[row])
                let b = CGPoint(x: columns[column + 1], y: rows[row])
                let c = CGPoint(x: columns[column + 1], y: rows[row + 1])
                let d = CGPoint(x: columns[column], y: rows[row + 1])
                for triangle in [[a, b, c], [a, c, d]] {
                    patches.append(PaperCornerPatch(source: triangle, transform: reflection,
                                                    depth: 0, back: false, shade: 0))
                    shades.append([0, 0, 0])
                }
            }
        }
        return Mesh(patches: patches, shades: shades, shadow: [], samples: samples)
    }

    /// 竖向或对角输入复用同一材料拱面；HTML 与 iOS 不再分叉为 ridge/twist 模型。
    static func diagonalArchMesh(for drag: PaperCornerDrag, direction: PageTurnDirection,
                                 stripCount: Int, readingOrder: ReaderReadingOrder) -> Mesh {
        mesh(for: drag, direction: direction, stripCount: stripCount, readingOrder: readingOrder)
    }

    private static func curledMesh(for drag: PaperCornerDrag, direction: PageTurnDirection,
                                   stripCount: Int) -> Mesh {
        guard let curled = PaperCornerCurlGeometry.curlDrag(for: drag, direction: direction) else { return .empty }
        let sourcePatches = PaperCornerCurlGeometry.patches(for: curled, stripCount: min(64, max(32, stripCount)))
        guard !sourcePatches.isEmpty else { return .empty }
        var patches: [PaperCornerPatch] = []
        patches.reserveCapacity(sourcePatches.count * 2)
        for patch in sourcePatches where patch.source.count >= 3 {
            for index in 1..<(patch.source.count - 1) {
                patches.append(PaperCornerPatch(source: [patch.source[0], patch.source[index], patch.source[index + 1]],
                                                transform: patch.transform, depth: patch.depth,
                                                back: patch.back, shade: patch.shade))
            }
        }
        guard !patches.isEmpty else { return .empty }
        var samples: [Sample] = []
        var sampleKeys: Set<Key> = []
        var shades: [[CGFloat]] = []
        samples.reserveCapacity(patches.reduce(0) { $0 + $1.source.count })
        sampleKeys.reserveCapacity(patches.count * 3)
        shades.reserveCapacity(patches.count)
        for patch in patches {
            let points = patch.projected
            for (source, point) in zip(patch.source, points) {
                let key = Key(u: source.x, v: source.y)
                guard sampleKeys.insert(key).inserted else { continue }
                let height = PaperCornerCurlGeometry.surfaceHeight(for: source, drag: curled)
                samples.append(Sample(source: source, point: point, worldPoint: point, height: height))
            }
            shades.append(Array(repeating: 0, count: patch.source.count))
        }
        return Mesh(patches: patches, shades: shades,
                    shadow: PaperCornerShadowGeometry.vertices(for: curled, patches: sourcePatches), samples: samples)
    }

    /// 新拱面在完成帧直接交给稳定页绘制，不需要提前隐藏纸面。
    static func visibleCompletionFraction(length: CGFloat) -> CGFloat {
        length.isFinite && length > 0 ? 1 : 1
    }

    static func mesh(for drag: PaperCornerDrag, direction: PageTurnDirection, stripCount: Int,
                     readingOrder: ReaderReadingOrder = .leftToRight) -> Mesh {
        guard drag.effect == .arch, (32...256).contains(stripCount),
              drag.translation.x.isFinite, drag.translation.y.isFinite,
              drag.archContactStrength.isFinite else { return .empty }

        let horizontal = drag.axis == .horizontal
        let page = materialPage(for: drag, direction: direction)
        let length = horizontal ? page.width : page.height
        let breadth = horizontal ? drag.canvasSize.height : drag.canvasSize.width
        guard length.isFinite, breadth.isFinite, length > 1e-7, breadth > 1e-7 else { return .empty }
        if drag.gestureProgress == 0 {
            if direction == .previous {
                let bookHinge = horizontal
                    ? (drag.inwardSign > 0 ? drag.page.minX : drag.page.maxX)
                    : (drag.inwardSign > 0 ? drag.page.minY : drag.page.maxY)
                return flatMesh(for: page, axis: drag.axis, reflectionHinge: bookHinge)
            }
            return flatMesh(for: page, axis: drag.axis)
        }
        if drag.gestureProgress == 1, drag.archContactStrength == 0 {
            return flatMesh(for: page, axis: drag.axis)
        }

        // source/material 坐标沿当前材料页从书脊走向自由边；previous 的材料页
        // 已经被映射到原书脊的另一侧，但屏幕 world 仍要回到原书脊。
        let sourceOutward = direction == .previous ? drag.inwardSign : -drag.inwardSign
        let hinge = horizontal
            ? (sourceOutward < 0 ? page.maxX : page.minX)
            : (sourceOutward < 0 ? page.maxY : page.minY)
        let bookHinge = horizontal
            ? (drag.inwardSign > 0 ? drag.page.minX : drag.page.maxX)
            : (drag.inwardSign > 0 ? drag.page.minY : drag.page.maxY)
        let worldHinge = direction == .previous ? bookHinge : hinge
        let worldOutward = direction == .previous ? drag.inwardSign : sourceOutward
        let originCross = clamp(cross(drag.origin, horizontal: horizontal), 0, breadth)
        let bendLength = direction == .previous ? length
            : clamp((primary(drag.origin, horizontal: horizontal) - hinge) * sourceOutward, 1e-7, length)

        let rowSpan = max(originCross, breadth - originCross, 1)
        let restingLambda: CGFloat = direction == .previous ? 1 : 0

        /// 触点（或松手起点）对应的每行姿态；未离开按下点时为静止平铺。
        /// 斜拖时纸张绕书脊锥形展开：每行 along 随 v 倾斜（上端离书脊近、下端远），拱高随之对角变化；
        /// cross 从书脊 0 到触点 offset，让自由边倾斜、触点跟手指，而非整张平移。
        func livePose(translation: CGPoint, row v: CGFloat) -> ArchPose {
            let movedPrimary = (horizontal ? translation.x : translation.y) * drag.inwardSign
            guard movedPrimary > 1e-9 else { return ArchPose(lambda: restingLambda, cross: 0) }
            let touch = CGPoint(x: drag.origin.x + translation.x, y: drag.origin.y + translation.y)
            let along = (primary(touch, horizontal: horizontal) - worldHinge) * worldOutward
            let offset = cross(touch, horizontal: horizontal) - originCross
            // 对角卷曲：手指上滑则上端 along 小（离书脊近、拱得高），下滑则下端拱得高。
            let rowAlong = along + offset * Self.diagonalTilt * (originCross - v) / rowSpan
            // 锥形展开：cross 随 v 反向倾斜，上端上移更多、下端下移少，自由边对角倾斜、触点跟手指。
            let rowCross = offset + abs(offset) * Self.diagonalTilt * (v - originCross) / rowSpan
            return solvePose(material: bendLength, primary: rowAlong, cross: rowCross)
        }

        // 松手后不再跟随线性插值的触点：沿拖动时的同一条物理路径走到终态——
        // 完成时继续绕书脊倒向另一侧并落平，取消时倒放回拱起、卸载并平铺回原处。
        let releaseEnd: CGFloat?
        if let release = drag.archRelease {
            let turnsOver = release.completed == (direction == .next)
            // 单页的书脊就是画布边缘：纸张越过书脊后已完全离屏，收尾只走到离屏时刻，
            // 不把后半段时长浪费在看不见的落平上；双页仍完整落到对侧页面。
            let spread = drag.page.size != drag.canvasSize
            releaseEnd = turnsOver ? (spread ? 1 : Self.exitLambda) : 0
        } else {
            releaseEnd = nil
        }
        func pose(row v: CGFloat) -> ArchPose {
            guard let release = drag.archRelease, let releaseEnd else {
                return livePose(translation: drag.translation, row: v)
            }
            let start = livePose(translation: release.translation, row: v)
            let s = clamp(release.fraction, 0, 1)
            // 已经越过离屏点的姿态不回退。
            let end = releaseEnd > restingLambda ? max(start.lambda, releaseEnd) : releaseEnd
            return ArchPose(lambda: start.lambda + (end - start.lambda) * s, cross: start.cross * (1 - s))
        }

        // 对角卷曲：手指在横拖时上下滑动，纸张沿对角线弯曲，隆起峰值跟随手指的横向位置。
        // 手指那一侧的纸角拱得更高、对侧较平，形成真实翻书的对角卷曲。

        /// 一行材料的弯曲几何：拱形所在竖直平面由弦方向 e1 与鼓起方向 e2 张成，e2 ⟂ e1。
        struct RowGeometry {
            let chord: CGFloat
            let profile: BucklingProfile
            let e1: Vector3, e2: Vector3
            let flapCosine: CGFloat, flapSine: CGFloat
            /// sin(俯仰角)：纸张翻起的程度，平铺与翻过去为 0、立起为 1。
            let turn: CGFloat
        }
        var rowCache: [CGFloat: RowGeometry] = [:]
        func row(_ v: CGFloat) -> RowGeometry {
            if let cached = rowCache[v] { return cached }
            let rowPose = pose(row: v)
            let lift = Self.phi(along: rowPose.lambda)
            let chord = bendLength * chordFraction(Self.alpha(along: rowPose.lambda))
            let offset = rowPose.cross
            // 锥形展开：cross 是纸张绕书脊的旋转分量，不压缩主轴向弦长 chord。
            let e1raw = Vector3(chord * cos(lift), offset, chord * sin(lift))
            let e1norm = max(1e-9, sqrt(chord * chord + offset * offset))
            let e1 = e1raw.scaled(1 / e1norm)
            let result = RowGeometry(chord: chord,
                profile: BucklingProfile(material: bendLength, chord: chord, globalLength: length),
                e1: e1,
                e2: Vector3(-sin(lift), 0, cos(lift)), flapCosine: cos(lift), flapSine: sin(lift),
                turn: sin(lift))
            rowCache[v] = result
            return result
        }
        func sourcePoint(_ u: CGFloat, _ v: CGFloat) -> CGPoint {
            axisPoint(hinge + sourceOutward * u, v, horizontal: horizontal)
        }

        /// 纸面坐标：x 沿 worldOutward 主轴、y 横向、z 垂直于页面。
        func surface(_ u: CGFloat, _ v: CGFloat) -> SurfacePoint {
            let geometry = row(v)
            let e1 = geometry.e1
            // 全长隆起 sin³：书脊/自由边贴页、中间隆起，整条曲线圆滑；对角卷曲由每行 along 倾斜体现。
            // 隆起沿纯垂直方向，不改主轴向也不改横向，触点投影严格跟手指。
            let rise = geometry.profile.rise(u)
            let along = u > bendLength + 1e-8 ? geometry.chord + (u - bendLength) : geometry.profile.along(u)
            let local = Vector3(e1.x * along, e1.y * along, e1.z * along + rise)
            let height = max(0, local.z)
            let world = axisPoint(worldHinge + worldOutward * local.x, v + local.y, horizontal: horizontal)
            // 俯视斜投影：只把“隆起”投到横向，书脊、触点和纸边贴页不漂移，隆起在中间可见。
            let projected = projectHeight(world, rise, horizontal: horizontal)
            // 明暗沿书脊→纸边渐变，随翻起增强：书脊侧亮、自由纸边暗，接近真书翻页的受光。
            let shade = maximumShade * geometry.turn * smooth(clamp(u / length, 0, 1))
            let sample = Sample(source: sourcePoint(u, v), point: projected, worldPoint: world, height: height)
            return SurfacePoint(sample: sample, shade: shade)
        }

        let columnCount = min(maxGridColumns, max(32, stripCount * 4))
        var columns = (0...columnCount).map { length * CGFloat($0) / CGFloat(columnCount) }
        columns.append(contentsOf: [0, length, bendLength])
        columns = unique(columns, limit: length)
        var rows = (0...maxGridRows).map { breadth * CGFloat($0) / CGFloat(maxGridRows) }
        rows.append(originCross)
        rows = unique(rows, limit: breadth)
        guard columns.count > 1, rows.count > 1 else { return .empty }

        var samples: [Sample] = []
        var cache: [Key: SurfacePoint] = [:]
        func value(_ u: CGFloat, _ v: CGFloat) -> SurfacePoint {
            let key = Key(u: u, v: v)
            if let cached = cache[key] { return cached }
            let result = surface(u, v)
            cache[key] = result
            samples.append(result.sample)
            return result
        }

        var patches: [PaperCornerPatch] = []
        var shades: [[CGFloat]] = []
        var shadow: [PaperCornerShadowVertex] = []
        patches.reserveCapacity((columns.count - 1) * (rows.count - 1) * 2)

        func appendTriangle(_ a: SurfacePoint, _ b: SurfacePoint, _ c: SurfacePoint) {
            let source = [a.sample.source, b.sample.source, c.sample.source]
            guard abs(signedArea(source)) > 1e-8,
                  let transform = projection(source[0], source[1], source[2],
                                              onto: a.sample.point, b.sample.point, c.sample.point) else { return }
            let triangleShades = [a.shade, b.shade, c.shade]
            let depth = (a.sample.height + b.sample.height + c.sample.height) / 3
            let projected = [a.sample.point, b.sample.point, c.sample.point]
            // 材料坐标始终保持正向；屏幕投影翻转时才进入纸背材质。
            // 不能按 drag direction 猜测，否则同一曲面在中途反折时会继续透印正面。
            let back = signedArea(source) * signedArea(projected) < 0
            patches.append(PaperCornerPatch(source: source, transform: transform, depth: depth,
                                            back: back, shade: triangleShades.reduce(0, +) / 3))
            shades.append(triangleShades)
        }

        for row in 0..<(rows.count - 1) {
            for column in 0..<(columns.count - 1) {
                let a = value(columns[column], rows[row])
                let b = value(columns[column + 1], rows[row])
                let c = value(columns[column + 1], rows[row + 1])
                let d = value(columns[column], rows[row + 1])
                appendTriangle(a, b, c)
                appendTriangle(a, c, d)
            }
        }

        // 自由纸边翻起后，在底页上沿“纸张正下方”（屏幕垂直方向）投下一条贴边深、向外渐隐的柔影；
        // 纸张拱形通过斜投影往上鼓，阴影落在纸张鼓起的正下方，而不是纸张的水平一侧。
        for index in 0..<(rows.count - 1) {
            let a = value(length, rows[index]).sample
            let b = value(length, rows[index + 1]).sample
            let turn = (row(rows[index]).turn + row(rows[index + 1]).turn) / 2
            // 自由边相对书脊的主轴位置：翻过书脊（进入对侧/离屏）时阴影淡出。
            let freePrimary = (primary(a.point, horizontal: horizontal) - worldHinge) * worldOutward
            let freeFraction = smooth(clamp(freePrimary / length, 0, 1))
            let active = turn * freeFraction
            guard active > 0.03 else { continue }
            let width = 2 + 12 * active
            let opacity = min(0.18, 0.14 * active)
            // 阴影投在纸张正下方（cross 正方向，屏幕下方/右方），贴自由边向外渐隐。
            let aOut = axisPoint(primary(a.point, horizontal: horizontal),
                                 cross(a.point, horizontal: horizontal) + width, horizontal: horizontal)
            let bOut = axisPoint(primary(b.point, horizontal: horizontal),
                                 cross(b.point, horizontal: horizontal) + width, horizontal: horizontal)
            for (p, o) in [(a.point, opacity), (b.point, opacity), (bOut, 0),
                           (a.point, opacity), (bOut, 0), (aOut, 0)] {
                shadow.append(PaperCornerShadowVertex(point: p, opacity: o))
            }
        }

        let order = patches.indices.sorted {
            patches[$0].depth == patches[$1].depth ? $0 < $1 : patches[$0].depth < patches[$1].depth
        }
        return Mesh(patches: order.map { patches[$0] },
                    shades: order.map { shades[$0] }, shadow: shadow, samples: samples)
    }

    // MARK: - 拱页姿态

    /// 一张纸从平铺到翻过书脊的完整物理路径，参数 lambda ∈ [0, 1]：
    /// 0 平铺在本页 → 指腹压缩出拱 → 拱到一定弯曲后整段绕书脊抬起 → 越过竖直向另一侧倒下 → 1 平铺在书脊另一侧。
    /// 弯曲角 alpha 为圆弧半圆心角（触点处纸面与弦的夹角），俯仰角 phi 为书脊到触点的弦相对页面抬起的角度。
    /// 触点在页面上的投影 X(lambda) 严格单调递减，因此任意手指位置都能唯一反解出姿态，拖动与收尾共用同一条路径。
    private struct ArchPose {
        let lambda: CGFloat
        let cross: CGFloat
    }

    /// 拱起阶段的最大弯曲角（约 31°，拱高约为接触段的 14%，圆滑浅拱而非深 V）。
    private static let peakAlpha: CGFloat = 0.55
    /// 弯曲角在此之前单调增长；之后保持，直到倒下后半程逐步卸载。
    private static let riseEnd: CGFloat = 0.45
    /// 俯仰角从此处开始增长：先把拱压满，再绕书脊抬起。
    private static let liftStart: CGFloat = 0.45
    /// 越过竖直（phi = π/2）后弯曲逐步卸载，落地时恢复平整。
    private static let unbendStart: CGFloat = 0.75
    /// 纸面明暗上限：沿书脊→纸边渐变，自由纸边最多压暗 22%，接近真书翻页的受光。
    private static let maximumShade: CGFloat = 0.22
    /// 对角卷曲的锥形倾斜强度：手指横向偏移越多，自由边上/下端反向倾斜越多。
    private static let diagonalTilt: CGFloat = 0.5

    /// sin(α)/α，α→0 用级数避免 0/0。
    private static func chordFraction(_ alpha: CGFloat) -> CGFloat {
        abs(alpha) < 1e-4 ? 1 - alpha * alpha / 6 : sin(alpha) / alpha
    }

    private static func alpha(along lambda: CGFloat) -> CGFloat {
        let t = clamp(lambda, 0, 1)
        if t < riseEnd { return peakAlpha * sin(.pi / 2 * t / riseEnd) }
        if t < unbendStart { return peakAlpha }
        return peakAlpha * (1 - smooth((t - unbendStart) / (1 - unbendStart)))
    }

    private static func phi(along lambda: CGFloat) -> CGFloat {
        .pi * smooth((clamp(lambda, 0, 1) - liftStart) / (1 - liftStart))
    }

    /// 拱形与触点外的纸边都位于弦的竖直平面内且鼓向 e2：俯仰角越过竖直时整张纸恰好全部越过书脊平面。
    /// - Returns: phi = π/2 对应的路径参数。
    static var exitLambda: CGFloat { liftStart + (1 - liftStart) / 2 }

    /// - Parameters: material: 书脊到触点的材料长度；primary: 触点到书脊的主轴距离（越过书脊为负）；cross: 对角卷曲的旋转偏移。
    /// - Returns: 投影触点与手指重合的唯一路径参数；超出路径两端时钳制到平铺端点。
    private static func solvePose(material: CGFloat, primary along: CGFloat, cross offset: CGFloat) -> ArchPose {
        guard material > 1e-9, along.isFinite, offset.isFinite else { return ArchPose(lambda: 0, cross: 0) }
        // 对角卷曲的 cross 是“锥形展开”（纸张绕书脊旋转），不压缩主轴向材料长度；
        // 拱起程度 lambda 只由主轴向 along 决定。
        let limited = clamp(offset, -0.95 * material, 0.95 * material)
        func projected(_ lambda: CGFloat) -> CGFloat {
            let chord = material * chordFraction(alpha(along: lambda))
            return chord * cos(phi(along: lambda))
        }
        if along >= projected(0) { return ArchPose(lambda: 0, cross: limited) }
        if along <= projected(1) { return ArchPose(lambda: 1, cross: limited) }
        var lower: CGFloat = 0, upper: CGFloat = 1
        for _ in 0..<44 {
            let middle = (lower + upper) / 2
            if projected(middle) > along { lower = middle } else { upper = middle }
        }
        return ArchPose(lambda: (lower + upper) / 2, cross: limited)
    }

    /// 全长圆滑隆起：rise(u) = amplitude · sin³(π·u/length) 覆盖整张纸，
    /// 书脊与自由边为零、中间隆起，触点落在下降段（轻微鼓出），整条曲线 C∞ 圆滑无折角。
    /// 振幅按拱形段材料弧长等于原长求解，保持材料不伸缩。
    fileprivate struct BucklingProfile {
        private static let steps = 64
        let material: CGFloat      // bendLength：书脊到触点的材料长度
        let chord: CGFloat         // 触点弦长（压缩后）
        let globalLength: CGFloat  // length：整张纸材料长度
        let amplitude: CGFloat

        static func shape(_ globalT: CGFloat) -> CGFloat {
            let s = sin(.pi * globalT)
            return s * s * s
        }

        init(material: CGFloat, chord: CGFloat, globalLength: CGFloat) {
            let length = max(1e-9, material)
            let span = min(length, max(0, chord))
            let total = max(1e-9, globalLength)
            func arc(_ amplitude: CGFloat) -> CGFloat {
                var sum: CGFloat = 0
                var previousU: CGFloat = 0
                var previousRise: CGFloat = 0
                for index in 1...Self.steps {
                    let u = length * CGFloat(index) / CGFloat(Self.steps)
                    let along = span * u / length
                    let s = sin(.pi * u / total)
                    let rise = amplitude * s * s * s
                    sum += hypot(along - span * previousU / length, rise - previousRise)
                    previousU = u
                    previousRise = rise
                }
                return sum
            }
            var amplitude: CGFloat = 0
            if span < length - 1e-7 {
                var lower: CGFloat = 0, upper = length
                for _ in 0..<32 {
                    let middle = (lower + upper) / 2
                    if arc(middle) < length { lower = middle } else { upper = middle }
                }
                amplitude = (lower + upper) / 2
            }
            self.material = length
            self.chord = span
            self.globalLength = total
            self.amplitude = amplitude
        }

        /// 弦向位置：拱形段沿弦线性压缩，触点处等于 chord。
        func along(_ u: CGFloat) -> CGFloat {
            chord * clamp(u / material, 0, 1)
        }
        /// 全长隆起高度。
        func rise(_ u: CGFloat) -> CGFloat {
            let t = clamp(u / globalLength, 0, 1)
            return amplitude * Self.shape(t)
        }
    }

    fileprivate struct Vector3 {
        let x: CGFloat, y: CGFloat, z: CGFloat
        init(_ x: CGFloat, _ y: CGFloat, _ z: CGFloat) { self.x = x; self.y = y; self.z = z }
        func scaled(_ k: CGFloat) -> Vector3 { Vector3(x * k, y * k, z * k) }
        func adding(_ other: Vector3) -> Vector3 { Vector3(x + other.x, y + other.y, z + other.z) }
        func dot(_ other: Vector3) -> CGFloat { x * other.x + y * other.y + z * other.z }
        var normalized: Vector3 {
            let n = sqrt(dot(self))
            return n > 1e-12 ? scaled(1 / n) : Vector3(0, 0, 1)
        }
    }

    private static func unique(_ values: [CGFloat], limit: CGFloat) -> [CGFloat] {
        values.filter(\.isFinite).map { clamp($0, 0, limit) }.sorted().reduce(into: [CGFloat]()) { result, value in
            if result.last.map({ abs($0 - value) > 1e-8 }) ?? true { result.append(value) }
        }
    }

    static func patches(for drag: PaperCornerDrag, direction: PageTurnDirection, stripCount: Int,
                        readingOrder: ReaderReadingOrder = .leftToRight) -> [PaperCornerPatch] {
        mesh(for: drag, direction: direction, stripCount: stripCount, readingOrder: readingOrder).patches
    }

    static func shadowVertices(for drag: PaperCornerDrag, direction: PageTurnDirection) -> [PaperCornerShadowVertex] {
        mesh(for: drag, direction: direction, stripCount: 64).shadow
    }
}
#endif
