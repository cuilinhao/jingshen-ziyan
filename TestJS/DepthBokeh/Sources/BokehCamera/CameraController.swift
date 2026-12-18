#if os(iOS)
@preconcurrency import AVFoundation
import Combine
import CoreVideo
import Metal
import UIKit
import BokehCore
import BokehMetal

/// 拍下来的一张带深度的照片（已降采样、深度已对齐），可以反复改光圈、改对焦点
public struct CapturedDepthPhoto: Identifiable {
    public let id = UUID()
    /// 线性光图像（传感器方向，未旋转；已按拍照时的倍率裁好）
    public let image: PlanarImage
    /// 原始视差图（已补洞，分辨率低于 image；渲染时再和图像对齐）
    public let disparity: FloatMap
    /// 显示方向
    public let orientation: UIImage.Orientation
    /// 拍照时的对焦点（原图归一化坐标）；相册导入的照片是自动挑的主体位置
    public var focusPoint: CGPoint
    /// 拍照时的光圈
    public let fNumber: Float
    /// 视差只有相对值（双摄视差 / AI 单目深度），不能换算成米
    public let isRelativeDepth: Bool
    /// 人像分割遮罩（传感器方向，0…1），画面里没人时为 nil
    public let personMask: FloatMap?
    /// 物体分割的标签图（传感器方向，0 = 背景，1…N = 各个物体）；编辑器里按对焦点选物体
    public var objectLabels: FloatMap? = nil
    /// 人像实例的标签图（传感器方向，0 = 不是人，1…N = 各个人）：对焦的人后面挨着的别人不跟着保持清晰
    public var personInstances: FloatMap? = nil
    /// 拍照时画面的 35mm 等效焦距（毫米，含裁切）：长焦的虚化按它放大，和预览一致；单目 AI 深度为 nil
    public var focalLength35mm: Float? = nil
    /// 拍照时锁定了对焦：锁定的对焦视差（重新构图以后，对焦点上可能已经是别的东西）。编辑器里重新点了对焦点就不用它
    public var lockedFocusDisparity: Float? = nil
    /// 照片里过曝、但 HDR 增益图说不是光源的地方（被灯照亮的白色表面），视差图分辨率，0…1：不做焦外高光提亮
    /// （HDRHighlights.nonLightMask）。照片没带增益图时为 nil，照旧只按亮度判断
    public var highlightExclusion: FloatMap? = nil
    /// 眼镜带（FaceBand：人脸框里眼睛那一条，传感器方向，0/1）：这一条里人像遮罩的软边也算人，伸出脸外的镜片不被虚化。
    /// 没有人脸为 nil
    public var faceBand: FloatMap? = nil
    /// Apple 拍照时给的眼镜遮罩（AVSemanticSegmentationMatte .glasses，传感器方向，0…1，照片一半左右的分辨率）。
    /// 有它就用它代替眼镜带（SubjectMatte.glassesAccessories）：镜片、镜框算人，贴着镜片的背景照旧按深度。
    /// 相机没给（不支持、没开深度、相册导入）为 nil
    public var glassesMatte: FloatMap? = nil
    /// 这张的深度测得出镜框（双摄视差）：眼镜遮罩也先看深度，遮罩里深度在后面、又连着遮罩外面背景的不算眼镜
    /// （眼镜遮罩会漏到贴着镜框的背景上，拍照调试包 photo-20261110-103706）。LiDAR 穿过镜片测到后面的墙，为 false
    public var glassesFollowDepth = false
    /// 眼镜那一块单独跑的 AI 深度（StillPhotoBuilder）：眼镜遮罩没收全的镜片按它补上（SubjectMatte.glassesByLocalDepth）。
    /// 没有眼镜、深度模型还没准备好时为 nil（照旧只用眼镜遮罩）
    public var glassesDepth: LocalDepth? = nil
    /// 静态照片发丝级精细抠图遮罩（MODNet + ViTMatte-Small，传感器方向，0…1）；画面中无人像或未启用时为 nil
    public var hairMatte: FloatMap? = nil
    /// 深度从哪来，编辑器里显示（「照片自带深度」「AI 深度」）；相机拍的为 nil
    public var depthSourceLabel: String? = nil
    /// 打开编辑器时提示一下（比如「拿不到原图，用的是已经虚化过的版本」）
    public var notice: String? = nil
}

/// 实时景深相机（核心状态、生命周期与公共接口）。
///
/// 职责已按模块拆分到同目录扩展文件：
///  - `CameraZoomCoordinator.swift`：前后切换、平滑变焦、路由调度与焦段刻度；
///  - `CameraSessionConfigurator.swift`：AVCaptureSession 事务配置、深度帧率/滤波、对焦设备控制与切镜头计时；
///  - `CameraFramePipeline.swift`：视频+深度同步回调、每帧分析与 Metal 预览渲染、异步 AI 深度调度；
///  - `CameraPhotoCapture.swift`：快门拍照设置、HDR 增益图 / Apple 语义遮罩提取与调试包导出。
public final class DepthCameraController: NSObject, ObservableObject, @unchecked Sendable {

    // MARK: - 给 UI 的状态（只在主线程修改）
    /// 预览显示（MetalPreviewView 用它画）。没有 Metal 时为 nil
    public let display: PreviewDisplay?
    /// 已经有画面了（之前界面显示转圈）
    @Published public internal(set) var hasPreviewFrame = false
    @Published public internal(set) var statusText = "正在启动相机…"
    @Published public internal(set) var lastPhoto: CapturedDepthPhoto?
    @Published public internal(set) var isCapturing = false
    @Published public internal(set) var isFrontCamera = false
    @Published public internal(set) var canSwitchCameras = false
    @Published public internal(set) var isSwitchingCamera = false
    /// 主体太近，景深已自动关闭
    @Published public internal(set) var isTooClose = false
    /// 当前深度来源（LiDAR / 双摄视差 / AI 深度）
    @Published public internal(set) var depthSourceLabel = ""
    /// 点数字后的 0.3 秒平滑变焦进行中（界面在这段时间按显示刷新率更新）
    @Published public internal(set) var isZoomGliding = false
    /// 调试数据录制（DebugRecorder）：正在录、录制状态文字、录好打包的 zip（AirDrop 用）
    @Published public internal(set) var isDebugRecording = false
    @Published public internal(set) var debugRecordingStatus = ""
    @Published public internal(set) var debugRecordingZip: URL?

    // MARK: - 变焦（界面和交互复用 DepthBokehCamera 2 的 ContinuousZoomControl / ZoomScale）
    /// 刻度盘上的倍率（1× = 主摄 24mm）
    @Published public internal(set) var zoomFactor: CGFloat = 1
    /// 可调范围（17 Pro Max：0.5×–4.17×，即 13–100mm；16 Pro：0.5×–5×，即 13–120mm）
    @Published public internal(set) var zoomRange: ClosedRange<CGFloat> = 1...1
    /// 快捷焦段（17 Pro Max：13、24、48、100mm；16 Pro：13、24、48、120mm）
    @Published public internal(set) var zoomStops: [ZoomStop] = []
    /// 换相机还没出第一帧：快门暂时不可用（刻度盘照常可以拖）
    @Published public internal(set) var isZoomSettling = true

    /// 实时预览输出的长边（像素）。清晰部分按这个分辨率显示
    public var previewLongSide = 1440
    /// 模糊部分在几分之一的分辨率上计算（3 = 1440 → 480），越大越快
    public var blurDownscale = 3
    /// 对焦面前后的全清晰区（相对对焦距离，0.06 = ±6%，和系统相机一致）
    public var focusTolerance: Float = 0.06
    /// 只在 `lensModel = .thinLens` 时使用：模拟镜头的 35mm 等效焦距
    public var virtualFocalLength: Float = 52
    /// 虚化模型。默认 `.system`：按系统相机实测标定，虚化量只和 ƒ、相对距离有关
    public var lensModel: LensParameters.Model = .system
    /// 让对焦的主体整个保持清晰（深度 + 颜色做主体遮罩，修正主体边缘深度不准）
    public var keepSubjectSharp = true
    /// 景深效果允许的最近对焦距离（米）。主体比这更近时，和系统相机一样自动关掉景深并提示离远一点。
    /// 只对 LiDAR 这种绝对深度生效（双摄视差、AI 深度换算不出米）
    public var minSubjectDistance: Float = 0.30
    /// 拍照后给编辑器的图像长边
    public var photoLongSide = 3024
    /// 每拍一张都存一份拍照调试包（PhotoDebugDump：原始照片文件、交给编辑器的图和深度、按快门那一刻的相机曝光参数），
    /// 相机界面右上角「发送数据」AirDrop 到 Mac。排查成片过曝（录屏 0.5x-baoguang）用；每张约 20–40 MB，默认关闭。
    /// 打开时还会向相机要 Apple 的人像和其他语义遮罩一起存进包里；眼镜遮罩始终用于拍照渲染，其余用于对比；
    /// 要在相机配置（启动、换镜头）之前打开才生效
    public var savePhotoDebug = false
    /// 换相机时新相机已经出画面、深度还没到：先显示没虚化的新画面（画面不停住），深度到了 0.2 秒淡入虚化。
    /// false = 以前的做法：一直停在上一帧，等新相机出帧并且深度到了（最多 0.8 秒）再淡入
    public var previewBeforeDepth = true
    /// 每次换相机后在状态行上显示 2 秒各阶段耗时（控制台总会打印）。排查切镜头卡顿用，不需要时关掉
    public var showSwitchTiming = true
    /// 换成另一个相机时拆旧、建新在同一次 begin/commitConfiguration 里，拍照输出不拆。
    /// false = 以前的做法（先 commit 一个空会话，所有输出都拆掉重建），用来对比耗时或者真机上出问题时退回去
    public var rebuildInOneTransaction = true
    /// 画面静止时隔帧处理（15 fps）。默认关：先测不降帧时的发热
    public var throttleWhenStill = false

    // MARK: - 渲染参数（UI 线程写、数据线程读，用锁保护）
    let paramLock = NSLock()
    var _fNumber: Float = 2.8
    var _useSegmentation = true
    var _focusLocked = false
    /// 对焦点：当前相机画面（未裁切）里的归一化坐标，传感器方向
    var _focusPoint = CGPoint(x: 0.5, y: 0.5)
    /// 按下快门的时间（拍照计时日志用，paramLock 保护）
    var captureRequestedAt: CFTimeInterval = 0
    /// 按下快门那一刻的相机状态（拍照调试包用，paramLock 保护）
    var captureCameraState: [String: Any] = [:]
    var focusResetPending = false
    // 预览平滑变焦（点数字时 0.3 秒、对数空间匀速）
    var glideFrom: CGFloat = 1
    var glideTo: CGFloat = 1
    var glideStart: CFTimeInterval = 0
    static let glideDuration: CFTimeInterval = 0.3

    /// 模拟光圈值
    public var fNumber: Float {
        get { paramLock.lock(); defer { paramLock.unlock() }; return _fNumber }
        set { paramLock.lock(); _fNumber = newValue; paramLock.unlock() }
    }

    /// 分割开关（人像遮罩、人像实例、物体分割）。关掉以后不跑 Vision 分割，虚化只按深度算：
    /// 头发 / 眼镜的边不修，对焦的人和物体也不再整体保持清晰（深度核心、按颜色补边照常，它们只看深度和颜色）。
    /// 看效果用的开关，代码都在；拍照也跟着这个开关。切换时清掉旧的分割结果，打开后马上重新分割
    public var useSegmentation: Bool {
        get { paramLock.lock(); defer { paramLock.unlock() }; return _useSegmentation }
        set {
            paramLock.lock()
            let changed = _useSegmentation != newValue
            _useSegmentation = newValue
            paramLock.unlock()
            if changed { segmenter.reset() }
        }
    }

    /// 锁定对焦：点一下对焦，对焦动画走完（约 0.4 秒）以后对焦距离就固定住，不再按对焦点重新测，镜头的对焦也锁住；
    /// 主体走开、手机移动、重新构图都不变，直到再点一次或者关掉。拍照也用锁定的对焦。
    /// 打开时锁住此刻的对焦；关掉以后回到「一直跟着对焦点测」
    public var focusLocked: Bool {
        get { paramLock.lock(); defer { paramLock.unlock() }; return _focusLocked }
        set {
            paramLock.lock()
            let changed = _focusLocked != newValue
            _focusLocked = newValue
            let point = _focusPoint
            paramLock.unlock()
            guard changed else { return }
            sessionQueue.async { self.lockDeviceFocus(newValue, point: point) }
        }
    }

    /// 预览此刻应该显示的倍率（点数字后的平滑变焦过程中介于新旧倍率之间）。任意线程
    public var previewZoom: CGFloat {
        paramLock.lock(); defer { paramLock.unlock() }
        return glideValueLocked(at: CACurrentMediaTime())
    }

    func glideValueLocked(at now: CFTimeInterval) -> CGFloat {
        let t = (now - glideStart) / Self.glideDuration
        guard t >= 0, t < 1, glideFrom > 0, glideTo > 0 else { return glideTo }
        let eased = CGFloat(t * t * (3 - 2 * t))
        return glideFrom * pow(glideTo / glideFrom, eased)
    }

    /// 平滑变焦在某个时刻的倍率（没在平滑变焦时就是刻度盘的倍率）。任意线程
    func glideZoom(at time: CFTimeInterval) -> CGFloat {
        paramLock.lock(); defer { paramLock.unlock() }
        return glideValueLocked(at: time)
    }

    /// 当前传感器画面的显示方向（镜像由显示层单独处理）。
    @Published public internal(set) var previewOrientation: UIImage.Orientation = .right

    // MARK: - 变焦调度（主线程）：同一时间只做一次相机操作，只保留最新的目标
    var lenses: [LensOption] = []
    var backZoomRange: ClosedRange<CGFloat> = 1...1
    var lastBackZoom: CGFloat = 1
    var pendingZoom: CGFloat?
    /// 待处理的倍率要换到它最合适的相机（手指已松开），而不只是继续裁切
    var pendingSettle = false
    var settleWork: DispatchWorkItem?
    /// 当前相机画面的视场倍率（主线程的副本）
    var activeStreamZoom: CGFloat?
    var activeDisplayZoom: CGFloat = 1
    var zoomOperationInFlight = false
    var zoomRevision = 0
    var latestFrameRevision = -1
    var glideToken = 0
    /// 屏幕上那一帧相对它的相机画面裁了多少（点按对焦换算坐标用）
    var displayedCrop: CGFloat = 1

    // MARK: - AVFoundation
    let session = AVCaptureSession()
    let sessionQueue = DispatchQueue(label: "depthbokeh.session")
    let dataQueue = DispatchQueue(label: "depthbokeh.data", qos: .userInitiated)
    let photoQueue = DispatchQueue(label: "depthbokeh.photo", qos: .userInitiated)
    // 每次重建会话都换新的，旧的同步器不会再拿着它们
    var videoOutput = AVCaptureVideoDataOutput()
    var depthOutput = AVCaptureDepthDataOutput()
    let photoOutput = AVCapturePhotoOutput()
    var synchronizer: AVCaptureDataOutputSynchronizer?
    // sessionQueue
    var device: AVCaptureDevice?
    var activePlan: CameraPlan?
    var isConfigured = false
    var captureRotationAngle: CGFloat = 90

    // MARK: - 每帧状态（只在 dataQueue 上访问）
    /// 每帧在 CPU 上的分析（对焦、主体太近、分层、主体种子、手机是否在动），云主机上的模拟测试跑的是同一份代码
    let analyzer = LiveFrameAnalyzer()
    /// GPU 渲染（着色器在后台编译好之前为 nil）
    var gpu: MetalBokehRenderer?
    let temporal = MetalTemporalState()
    var textureCache: CVMetalTextureCache?
    /// 输出纹理（轮流用；换相机时整组换新的，屏幕上淡出的那一帧不会被覆盖）
    var outputs: [MTLTexture] = []
    var outputIndex = 0
    /// 已经交给 GPU、还没算完的帧
    var framesInFlight = 0
    var frameCounter = 0
    var gpuTimes: [Double] = []
    var shownTimes: [CFTimeInterval] = []
    /// 画面从什么时候开始静止（静止一会儿后隔帧处理）
    var stillSince: CFTimeInterval?
    var lastRenderInputs: (fNumber: Float, zoom: CGFloat)?
    /// 系统压力（发热、耗电），由相机设备的 systemPressureState 更新（paramLock 保护）
    var _pressureLevel = 0
    var pressureObservation: NSKeyValueObservation?
    var acceptedVideoOutput: AVCaptureVideoDataOutput?
    var acceptedSynchronizer: AVCaptureDataOutputSynchronizer?
    var tooCloseState = false
    var frameTimes: [Double] = []
    /// 拍完照、在编辑器里调景深时暂停预览处理（省电、不发热，编辑器渲染也更快）
    var previewPaused = false
    /// 人像分割（Vision）：对焦在人身上时，整个人（包括伸出脸外的眼镜框）保持清晰
    let segmenter = PersonSegmenter()
    /// 0.5× 超广角等无硬件深度线路的异步 AI 深度执行器
    let monoRunner = AsyncMonocularDepthRunner()
    /// 当前相机的视场倍率（每帧都按它和 previewZoom 算裁切）
    var streamZoom: CGFloat = 1
    var frameRotation = 90
    var frameOrientation: CGImagePropertyOrientation = .right
    var frameMirrored = false
    var depthEnabled = false
    /// 这条线路本来就有硬件深度：深度晚到时沿用上一张，不切到 AI 深度
    var depthExpected = false
    var hardwareSource: DepthSource = .monocular
    var cachedDepth: FloatMap?
    var cachedDepthRelative = false
    var cachedDepthTime = CMTime.invalid
    /// 沿用的深度已经用了几帧（0 = 这一帧有新深度）。渲染时把上一帧的深度搬到这一帧（StaleDepth）
    var cachedDepthAge = 0
    /// 上一帧画面在不在动（决定人像 / 物体分割跑多勤）
    var sceneMoving = true
    /// 上一帧分析时，人像 / 对焦物体的遮罩那块是不是变了不少（分割跑多勤）
    var personMaskStale: Bool?
    var objectMaskStale: Bool?
    /// 最近一秒：新深度到了几次、深度被丢了几次（状态栏显示，看深度是不是跟得上画面）
    var freshDepthTimes: [CFTimeInterval] = []
    var droppedDepthTimes: [CFTimeInterval] = []
    var lastFrameUsedHardwareDepth: Bool?
    var lastMonoMap: FloatMap?
    var monoRange: DepthRange?
    var lastConsumedMonoRevision = -1
    var cachedMonoAge = 0
    var frameZoomRevision = 0
    var minimumFrameTimestamp = CMTime.invalid
    var notifyZoomFrame = false
    /// 换相机后，新画面可以替换屏幕上的最后一帧之前为 false
    var routeReady = true
    var routeFrames = 0
    var routeStart: CFTimeInterval = 0
    /// 新相机的画面已经显示了，但深度还没到（显示的是原图）：深度一到就淡入虚化，在那之前快门不可用
    var depthFadePending = false
    /// 这次换相机还在计时
    var routeTracing = false
    /// 最近处理帧的平均间隔（秒）：往广的方向平滑变焦时按它提前出图
    var frameInterval: CFTimeInterval = 1.0 / 30
    var lastFrameStart: CFTimeInterval = 0
    /// 新相机出几帧以后才替换屏幕上保留的最后一帧（头一两帧曝光、白平衡可能还没稳）
    static let routeSettleFrames = 2
    /// 换相机后最多等深度多久（秒）
    static let routeDepthTimeout: CFTimeInterval = 0.8
    /// 画面静止多久以后开始隔帧处理（秒）
    static let stillThrottleDelay: CFTimeInterval = 1.5

    // MARK: - 换镜头计时（排查卡顿用）
    /// 一次换相机各阶段的时间点（CACurrentMediaTime）。主线程开始、sessionQueue 配置、dataQueue 收帧，traceLock 保护
    struct SwitchTrace {
        var label: String
        var requested: CFTimeInterval
        var configStart: CFTimeInterval = 0
        var rebuilt = false
        var torndown: CFTimeInterval = 0
        var committed: CFTimeInterval = 0
        var firstVideo: CFTimeInterval = 0
        var firstDepth: CFTimeInterval = 0
        var firstShown: CFTimeInterval = 0
    }
    let traceLock = NSLock()
    var trace: SwitchTrace?
    var lastPublishedZoom: CGFloat = 1
    var reportedSource: DepthSource = .starting
    // 拍照时用：最近一帧的裁切
    var lastFrameCrop: CGFloat = 1
    /// 正在录的调试数据（dataQueue）
    var recorder: DebugRecorder?
    /// 调试录制：先按这条线路平时的深度滤波设置录几秒，再换成相反的设置录几秒（对比系统滤波补洞补得对不对）
    static let recordNormalSeconds: Double = 3
    static let recordSwappedSeconds: Double = 2
    /// 当前线路用不用系统的深度滤波（sessionQueue）。拍照的深度跟预览一致
    var depthFiltering = true
    /// 最近一帧的对焦视差、那一帧是不是锁定了对焦（拍照用，dataQueue）
    var lastFocusDisparity: Float?
    var lastFocusWasLocked = false
    var statusHoldUntil: CFTimeInterval = 0

    public override init() {
        display = PreviewDisplay()
        super.init()
        display?.zoomProvider = { [weak self] in self?.previewZoom ?? 1 }
        // 编译着色器（0.1–0.3 秒）放在数据队列上：相机出第一帧之前做完，帧处理也在这个队列上
        dataQueue.async { self.setUpGPU() }
    }

    /// dataQueue
    private func setUpGPU() {
        guard let display else {
            setStatus("这台设备不支持 Metal")
            return
        }
        do {
            let renderer = try MetalBokehRenderer(device: display.device)
            var cache: CVMetalTextureCache?
            CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, display.device, nil, &cache)
            gpu = renderer
            textureCache = cache
            display.attach(renderer)
        } catch {
            setStatus("GPU 着色器编译失败：\(error)")
        }
    }

    // MARK: - 启停

    public func start() {
        // 先预热拍照要用的 Vision 模型（高质量人像分割、人像实例、物体分割），再加载 0.5× 超广角的 AI 深度模型。
        let loadDepthModel = DepthModelStore.shared.isAvailableOffline
        DispatchQueue.global(qos: .userInitiated).async {
            PersonSegmenter.warmUpPhotoModels()
            if loadDepthModel { DepthModelStore.shared.prepare() }
            // 错峰启动发丝模型 ANE 预热，避免首启与深度模型抢占编译资源
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 1.5) {
                HairMatteEstimator.shared.prepare()
            }
        }
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            sessionQueue.async { self.configureIfNeededAndRun() }
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { granted in
                if granted {
                    self.sessionQueue.async { self.configureIfNeededAndRun() }
                } else {
                    self.setStatus("没有相机权限")
                }
            }
        default:
            setStatus("没有相机权限，请到「设置」里打开")
        }
    }

    public func stop() {
        sessionQueue.async {
            if self.session.isRunning { self.session.stopRunning() }
        }
    }

    /// 暂停 / 恢复预览处理（相机不关，恢复时马上有画面）。打开照片编辑器时暂停：
    /// 预览每帧要占满好几个 CPU 核，和编辑器的全分辨率渲染抢 CPU，手机发热后整体降频，回到取景时就会卡
    public func setPreviewPaused(_ paused: Bool) {
        dataQueue.async {
            guard self.previewPaused != paused else { return }
            self.previewPaused = paused
            if !paused {
                self.analyzer.resetHistory()
                self.temporal.reset()
                self.stillSince = nil
            }
        }
    }

    /// 编辑器已经拿到照片：释放这张照片（全分辨率浮点图约 80 MB）
    public func clearLastPhoto() {
        lastPhoto = nil
    }

    // MARK: - 对焦

    /// 点按对焦。point 是屏幕上那一帧（传感器方向）里的归一化坐标（用 ImageBridge.rawPoint 从屏幕坐标换算）
    public func focus(atRawPoint point: CGPoint) {
        guard !isSwitchingCamera else { return }
        // 屏幕上的帧是从相机画面中间裁出来的：换算回整个相机画面
        let c = max(displayedCrop, 1)
        let p = CGPoint(x: min(max(0.5 + (point.x - 0.5) / c, 0), 1),
                        y: min(max(0.5 + (point.y - 0.5) / c, 0), 1))
        paramLock.lock(); _focusPoint = p; focusResetPending = true; paramLock.unlock()
        sessionQueue.async { self.focusDevice(at: p) }
    }

    // MARK: - 调试录制

    /// 录一段调试数据（主线程）：先按这条线路平时的深度滤波设置录 3 秒，再换成相反的设置录 2 秒，然后恢复、写文件、打包。
    public func startDebugRecording() {
        dispatchPrecondition(condition: .onQueue(.main))
        guard !isDebugRecording, let rec = DebugRecorder() else { return }
        isDebugRecording = true
        debugRecordingZip = nil
        debugRecordingStatus = "录制中…"
        sessionQueue.async {
            let normal = self.depthFiltering
            func label(_ on: Bool) -> String { on ? "深度滤波开" : "深度滤波关" }
            rec.mark(normal ? "start_filter_on" : "start_filter_off")
            self.dataQueue.async { self.recorder = rec }
            DispatchQueue.main.async { self.debugRecordingStatus = "录制中 · \(label(normal))（3 秒）" }
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.recordNormalSeconds) {
                self.debugRecordingStatus = "录制中 · \(label(!normal))（2 秒）"
                self.sessionQueue.async {
                    self.depthOutput.isFilteringEnabled = !normal
                    rec.mark(normal ? "filter_off" : "filter_on")
                }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.recordNormalSeconds + Self.recordSwappedSeconds) {
                self.debugRecordingStatus = "保存中…"
                self.sessionQueue.async {
                    self.depthOutput.isFilteringEnabled = self.depthFiltering
                    rec.mark("filter_restored")
                    let meta = self.recordingMeta()
                    self.dataQueue.async {
                        self.recorder = nil
                        rec.finish(meta: meta) { zip in
                            self.isDebugRecording = false
                            self.debugRecordingZip = zip
                            self.debugRecordingStatus = zip != nil ? "已保存 \(rec.folder.lastPathComponent)"
                                : "已保存 \(rec.folder.lastPathComponent)（打包失败，可在「文件」App 里取）"
                        }
                    }
                }
            }
        }
    }

    /// sessionQueue：录制的元数据（机型、系统、相机设备和格式）
    private func recordingMeta() -> [String: Any] {
        var sys = utsname()
        uname(&sys)
        let model = withUnsafeBytes(of: &sys.machine) { raw in
            String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
        }
        var meta: [String: Any] = [
            "model": model,
            "system": ProcessInfo.processInfo.operatingSystemVersionString,
            "previewLongSide": previewLongSide,
            "blurDownscale": blurDownscale,
            "lens": ["referenceFocalLength": Double(LensParameters.referenceFocalLength),
                     "focalScalingExponent": Double(LensParameters.focalScalingExponent),
                     "toleranceScalingExponent": Double(LensParameters.toleranceScalingExponent),
                     "minScaledFrontTolerance": Double(LensParameters.minScaledFrontTolerance),
                     "defaultBlurK": Double(LensParameters.defaultBlurK)],
            // 前一段按线路平时的设置（normalDepthFiltering），后一段相反
            "recordNormalSeconds": Self.recordNormalSeconds,
            "recordSwappedSeconds": Self.recordSwappedSeconds,
            "normalDepthFiltering": depthFiltering,
        ]
        if let d = device {
            meta["device"] = [
                "type": d.deviceType.rawValue,
                "name": d.localizedName,
                "videoZoomFactor": Double(d.videoZoomFactor),
                "activePrimaryConstituent": d.activePrimaryConstituent?.deviceType.rawValue ?? "",
                "constituents": d.constituentDevices.map { $0.deviceType.rawValue },
                "switchOverZoomFactors": d.virtualDeviceSwitchOverVideoZoomFactors.map { $0.doubleValue },
                "format": "\(d.activeFormat)",
                "depthFormat": d.activeDepthDataFormat.map { "\($0)" } ?? "",
                "lensPosition": Double(d.lensPosition),
                "focusMode": d.focusMode.rawValue,
            ] as [String: Any]
        }
        return meta
    }

    func setStatus(_ text: String) {
        DispatchQueue.main.async { self.statusText = text }
    }

    /// 临时提示（2 秒后恢复正常的状态行）
    func showStatusMessage(_ text: String) {
        statusText = text
        statusHoldUntil = CACurrentMediaTime() + 2
    }
}
#endif
