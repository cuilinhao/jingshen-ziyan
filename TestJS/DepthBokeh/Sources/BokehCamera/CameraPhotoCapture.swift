#if os(iOS)
@preconcurrency import AVFoundation
import ImageIO
import QuartzCore
import UIKit
import BokehCore

/// `DepthCameraController` 快门拍照与成片构建扩展。
extension DepthCameraController {

    public func capturePhoto() {
        dispatchPrecondition(condition: .onQueue(.main))
        guard !isCapturing, !isZoomSettling else { return }
        isCapturing = true
        sessionQueue.async {
            guard self.session.isRunning, self.photoOutput.connection(with: .video) != nil else {
                DispatchQueue.main.async { self.isCapturing = false }
                return
            }
            let settings: AVCapturePhotoSettings
            if self.photoOutput.availablePhotoCodecTypes.contains(.hevc) {
                settings = AVCapturePhotoSettings(format: [AVVideoCodecKey: AVVideoCodecType.hevc])
            } else {
                settings = AVCapturePhotoSettings()
            }
            let dims = self.photoOutput.maxPhotoDimensions
            if dims.width > 0 && dims.height > 0 { settings.maxPhotoDimensions = dims }
            if self.photoOutput.isDepthDataDeliveryEnabled {
                settings.isDepthDataDeliveryEnabled = true
                // 和预览一样：大多数线路让系统先补洞、平滑；长焦双摄不用（usesSystemDepthFilter），照片和预览才一致
                settings.isDepthDataFiltered = self.depthFiltering
                if self.savePhotoDebug && self.photoOutput.isPortraitEffectsMatteDeliveryEnabled {
                    settings.isPortraitEffectsMatteDeliveryEnabled = true
                }
                if !self.photoOutput.enabledSemanticSegmentationMatteTypes.isEmpty {
                    settings.enabledSemanticSegmentationMatteTypes = self.photoOutput.enabledSemanticSegmentationMatteTypes
                }
            }
            if let conn = self.photoOutput.connection(with: .video) {
                if conn.isVideoRotationAngleSupported(self.captureRotationAngle) {
                    conn.videoRotationAngle = self.captureRotationAngle
                }
                // 自拍预览镜像，照片保留真实方向；深度和照片始终保持一致。
                if conn.isVideoMirroringSupported {
                    conn.automaticallyAdjustsVideoMirroring = false
                    conn.isVideoMirrored = false
                }
            }
            var state: [String: Any] = [:]
            if self.savePhotoDebug, let d = self.device {
                state = PhotoDebugDump.cameraState(d)
                state["photoQualityPrioritization"] = settings.photoQualityPrioritization.rawValue
                state["maxPhotoQualityPrioritization"] = self.photoOutput.maxPhotoQualityPrioritization.rawValue
                state["maxPhotoDimensions"] = [Int(settings.maxPhotoDimensions.width), Int(settings.maxPhotoDimensions.height)]
                state["portraitEffectsMatteSupported"] = self.photoOutput.isPortraitEffectsMatteDeliverySupported
                state["portraitEffectsMatteRequested"] = settings.isPortraitEffectsMatteDeliveryEnabled
                state["availableSemanticMattes"] = self.photoOutput.availableSemanticSegmentationMatteTypes
                    .map { PhotoDebugDump.matteName($0) }
                state["requestedSemanticMattes"] = settings.enabledSemanticSegmentationMatteTypes
                    .map { PhotoDebugDump.matteName($0) }
            }
            self.paramLock.lock()
            self.captureRequestedAt = CACurrentMediaTime()
            self.captureCameraState = state
            self.paramLock.unlock()
            self.photoOutput.capturePhoto(with: settings, delegate: self)
        }
    }
}

// MARK: - 拍照回调

extension DepthCameraController: AVCapturePhotoCaptureDelegate {
    public func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto,
                            error: Error?) {
        let fNumber = self.fNumber, longSide = photoLongSide
        let segmentationOn = useSegmentation
        paramLock.lock()
        let streamFocus = _focusPoint
        let requestedAt = captureRequestedAt
        let cameraState = captureCameraState
        paramLock.unlock()
        let callbackAt = CACurrentMediaTime()
        guard error == nil, let cgFull = photo.cgImageRepresentation() else {
            DispatchQueue.main.async {
                self.showStatusMessage("拍照失败：\(error?.localizedDescription ?? "没有图像数据")")
                self.isCapturing = false
            }
            return
        }
        // 和预览一样的裁切（两个深度倍率点之间相机停在低的那个点）
        let (crop, monoRoute, streamOrientation, frameZoom, lockedFocus, lockedMonoRange, depthSource) = dataQueue.sync {
            (self.lastFrameCrop, !self.depthExpected, self.frameOrientation, self.lastPublishedZoom,
             self.lastFocusWasLocked ? self.lastFocusDisparity : nil,
             self.lastFocusWasLocked && !self.depthExpected ? self.monoRange : nil,
             self.hardwareSource)
        }
        let syncedAt = CACurrentMediaTime()
        let depth = photo.depthData
        let photoFocalLength = LensParameters.effectiveFocalLength35mm(zoom: Float(frameZoom),
                                                                       isMonocular: depth == nil && monoRoute)
        // 双摄视差测得出镜框：眼镜遮罩先看深度。LiDAR 穿过镜片测到后面的墙，照旧只信眼镜遮罩
        let glassesFollowDepth = depth != nil && depthSource == .dualCamera
        let orientationRaw = (photo.metadata[kCGImagePropertyOrientation as String] as? NSNumber)?.uint32Value ?? 1
        let photoOrientation = CGImagePropertyOrientation(rawValue: orientationRaw) ?? .up
        let orientation = ImageBridge.uiOrientation(photoOrientation)
        // 照片输出可能为竖装传感器补偿像素方向；先转到正向图，再转入照片的原始坐标。
        let uprightFocus: CGPoint
        switch streamOrientation {
        case .right: uprightFocus = CGPoint(x: 1 - streamFocus.y, y: streamFocus.x)
        case .left: uprightFocus = CGPoint(x: streamFocus.y, y: 1 - streamFocus.x)
        case .down: uprightFocus = CGPoint(x: 1 - streamFocus.x, y: 1 - streamFocus.y)
        default: uprightFocus = streamFocus
        }
        let photoFocus = ImageBridge.rawPoint(fromDisplayed: uprightFocus, orientation: orientation)
        let c = max(crop, 1)
        let focus = CGPoint(x: min(max(0.5 + (photoFocus.x - 0.5) * c, 0), 1),
                            y: min(max(0.5 + (photoFocus.y - 0.5) * c, 0), 1))

        let dumpDebug = savePhotoDebug
        let fileData = photo.fileDataRepresentation()
        let photoMetadata: [String: Any] = dumpDebug ? photo.metadata : [:]
        var debugInfo: [String: Any] = [:]
        if dumpDebug {
            debugInfo["model"] = PhotoDebugDump.machineModel()
            debugInfo["system"] = ProcessInfo.processInfo.operatingSystemVersionString
            debugInfo["camera"] = cameraState
            let resolved = photo.resolvedSettings.photoDimensions
            debugInfo["resolvedPhotoDimensions"] = [Int(resolved.width), Int(resolved.height)]
            debugInfo["fullImage"] = [cgFull.width, cgFull.height]
            debugInfo["crop"] = Double(c)
            debugInfo["streamFocusPoint"] = [Double(streamFocus.x), Double(streamFocus.y)]
            debugInfo["focusPoint"] = [Double(focus.x), Double(focus.y)]
            debugInfo["orientation"] = Int(orientationRaw)
            debugInfo["fNumber"] = Double(fNumber)
            debugInfo["frameZoom"] = Double(frameZoom)
            debugInfo["focalLength35mm"] = photoFocalLength.map { Double($0) } ?? NSNull()
            debugInfo["monoRoute"] = monoRoute
            debugInfo["depthSource"] = depthSource.label
            debugInfo["depthAccuracyRelative"] = depth.map { ($0.depthDataAccuracy == .relative) as Any } ?? NSNull()
            debugInfo["lockedFocusDisparity"] = lockedFocus.map { Double($0) as Any } ?? NSNull()
            debugInfo["segmentation"] = segmentationOn
            debugInfo["photoLongSide"] = longSide
            debugInfo["editor"] = ["blurDownscale": 3, "focusTolerance": 0.06, "lensModel": "system",
                                   "keepSubjectSharp": true, "virtualFocalLength": 52,
                                   "layersPerSide": RenderQuality.photo.layersPerSide,
                                   "highlightThreshold": Double(RenderQuality.photo.highlightThreshold),
                                   "highlightGain": Double(RenderQuality.photo.highlightGain)] as [String: Any]
        }
        let dumpInfo = debugInfo
        let glassesRaw = photo.semanticSegmentationMatte(for: .glasses)
            .flatMap { PersonSegmenter.sensorMask($0.mattingImage, orientation: .up) }
        print("[Photo] Apple 眼镜遮罩：" + (glassesRaw.map { "\($0.width)×\($0.height)" } ?? "没有（编辑器用眼镜带）"))
        var rawMattes: [String: FloatMap] = [:]
        if dumpDebug {
            if let m = photo.portraitEffectsMatte,
               let map = PersonSegmenter.sensorMask(m.mattingImage, orientation: .up) {
                rawMattes["portrait"] = map
            }
            for type in output.enabledSemanticSegmentationMatteTypes {
                if let m = photo.semanticSegmentationMatte(for: type),
                   let map = PersonSegmenter.sensorMask(m.mattingImage, orientation: .up) {
                    rawMattes[PhotoDebugDump.matteName(type)] = map
                }
            }
            let sizes = rawMattes.keys.sorted().map { "\($0) \(rawMattes[$0]!.width)×\(rawMattes[$0]!.height)" }
            print("[PhotoDebug] Apple 遮罩：" + (sizes.isEmpty ? "没有" : sizes.joined(separator: "、")))
        }
        let appleMattes = rawMattes

        photoQueue.async {
            var steps = [String(format: "相机出片 %.0fms", (callbackAt - requestedAt) * 1000),
                         String(format: "等数据队列 %.0fms", (syncedAt - callbackAt) * 1000)]
            var stepStart = CACurrentMediaTime()
            func mark(_ name: String) {
                let now = CACurrentMediaTime()
                steps.append(String(format: "%@ %.0fms", name, (now - stepStart) * 1000))
                stepStart = now
            }
            let cg = ImageBridge.centerCrop(cgFull, by: c)
            let image = ImageBridge.planarImage(from: cg, maxLongSide: longSide)
            mark("裁切转换")
            var disparity: FloatMap?
            var relative = false
            if let depth {
                disparity = ImageBridge.disparityMap(from: depth).centerCropped(by: Float(c))
                relative = depth.depthDataAccuracy == .relative
            } else if monoRoute, let estimator = DepthModelStore.shared.estimator {
                if let lockedMonoRange {
                    disparity = estimator.estimate(cgImage: cgFull, orientation: photoOrientation,
                                                   fixedRange: lockedMonoRange)?.centerCropped(by: Float(c))
                } else {
                    disparity = estimator.estimate(cgImage: cg, orientation: photoOrientation)
                }
                relative = disparity != nil
            }
            mark("深度")
            let built = StillPhotoBuilder.build(.init(cgImage: cg, image: image, orientation: photoOrientation,
                                                      displayOrientation: orientation, disparity: disparity,
                                                      isRelativeDepth: relative, fileData: fileData,
                                                      gainCrop: Float(c), focusPoint: focus, fNumber: fNumber,
                                                      focalLength35mm: photoFocalLength,
                                                      lockedFocusDisparity: lockedFocus,
                                                      segmentation: segmentationOn, depthSourceLabel: nil,
                                                      glassesMatte: glassesRaw?.centerCropped(by: Float(c)),
                                                      glassesFollowDepth: glassesFollowDepth),
                                                mark: mark)
            let hasDepth = disparity != nil
            let alignedGain = built.alignedGain
            print("[Photo] " + steps.joined(separator: " · "))
            let captured = built.photo
            DispatchQueue.main.async {
                self.lastPhoto = captured
                self.isCapturing = false
                if !hasDepth { self.showStatusMessage("这张照片没有深度数据") }
            }
            if dumpDebug {
                let gainForDump = alignedGain
                let mattesForDump = appleMattes.mapValues { $0.centerCropped(by: Float(c)) }
                DispatchQueue.global(qos: .utility).async {
                    let zip = PhotoDebugDump.save(photo: captured, fileData: fileData, metadata: photoMetadata,
                                                  info: dumpInfo, gainMap: gainForDump, appleMattes: mattesForDump)
                    DispatchQueue.main.async {
                        guard let zip, !self.isDebugRecording else { return }
                        self.debugRecordingZip = zip
                        self.debugRecordingStatus = "拍照调试包 \(zip.deletingPathExtension().lastPathComponent)"
                    }
                }
            }
        }
    }
}
#endif
