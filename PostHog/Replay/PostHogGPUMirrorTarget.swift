#if os(iOS) && canImport(Metal) && (!SWIFT_PACKAGE || SessionReplay)
    import Metal
    import QuartzCore
    import UIKit

    extension PostHogGPUMirrorCapture {
        enum Readback {
            case image(CGImage)
            /// Every pixel transparent. An opaque window paints at least its background, so for one this is a render
            /// that didn't happen; a clear window above another can legitimately draw nothing.
            case blank
            case failed

            var image: CGImage? {
                if case let .image(image) = self { return image }
                return nil
            }
        }

        /// A cached renderer and the texture it draws into, for one output size.
        final class Target {
            let texture: MTLTexture
            let renderer: CARenderer
            let queue: MTLCommandQueue
            let scale: CGFloat
            /// Owned by the main thread only so `CATransaction.commit()` never runs off-main.
            private var wrapper: CALayer?
            let pixelBounds: CGRect
            /// The clear the latest `render` encoded: the only part of a render whose result can be checked, since
            /// CARenderer doesn't expose its own command buffer.
            private var lastClear: MTLCommandBuffer?
            /// Held across `CARenderer.render()` on `encodeQueue` and `wrapper` attachment/detachment on main so
            /// `CARenderer` never reads `wrapper` while main mutates its sublayers.
            private let renderLock = NSLock()
            private let stateLock = NSLock()
            /// Token of the root layer currently attached to `wrapper`; read off-main by `renderIfAttached` instead
            /// of touching `wrapper.sublayers`. Monotonic so a replaced frame can never match a later root that
            /// reuses a deallocated layer's address.
            private var attachedToken: UInt64?
            /// Strictly increasing counter for `attachedToken`, guarded by `stateLock`.
            private var nextAttachmentToken: UInt64 = 0
            /// True when `detachOnMain` landed while `render()` held `renderLock` and needs a follow-up hop to main.
            private var detachPending = false
            /// The texture's layout, BGRA premultiplied.
            static let bgraBitmapInfo = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue

            /// Any thread: creates only the Metal texture and `CARenderer`. Call `prepareWrapperOnMain()` on main
            /// before rendering.
            private init(texture: MTLTexture, queue: MTLCommandQueue, scale: CGFloat) {
                self.texture = texture
                self.scale = scale
                self.queue = queue
                var options: [AnyHashable: Any] = [kCARendererMetalCommandQueue: queue]
                options[kCARendererColorSpace] = CGColorSpace(name: CGColorSpace.sRGB)
                renderer = CARenderer(mtlTexture: texture, options: options)
                pixelBounds = CGRect(x: 0, y: 0, width: texture.width, height: texture.height)
                renderer.bounds = pixelBounds
            }

            func prepareWrapperOnMain() {
                dispatchPrecondition(condition: .onQueue(.main))
                guard wrapper == nil else { return }
                let wrapper = CALayer()
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                wrapper.anchorPoint = .zero
                wrapper.position = .zero
                wrapper.bounds = pixelBounds
                wrapper.sublayerTransform = CATransform3DMakeScale(scale, scale, 1)
                // CARenderer draws drawn and image contents upside down; flipping the wrapper and then the rows on
                // readback brings both back upright.
                wrapper.isGeometryFlipped = true
                CATransaction.commit()
                renderer.layer = wrapper
                self.wrapper = wrapper
            }

            func attachOnMain(_ makeRoot: () -> CALayer) -> UInt64? {
                dispatchPrecondition(condition: .onQueue(.main))
                prepareWrapperOnMain()
                guard let wrapper else { return nil }
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                let root = makeRoot()
                return renderLock.withLock {
                    let previous = wrapper.sublayers
                    wrapper.sublayers = [root]
                    previous?.forEach(Frame.tearDown)
                    CATransaction.commit()
                    CATransaction.flush()
                    return stateLock.withLock {
                        nextAttachmentToken &+= 1
                        attachedToken = nextAttachmentToken
                        detachPending = false
                        return nextAttachmentToken
                    }
                }
            }

            /// Encodes a render of the wrapper's committed tree on `queue` if `token` is still attached, without
            /// waiting for the GPU. Never mutates `CALayer`s or commits a `CATransaction`.
            func renderIfAttached(_ token: UInt64) -> Bool {
                let rendered: Bool = renderLock.withLock {
                    guard stateLock.withLock({ attachedToken == token }) else { return false }
                    return render()
                }
                if stateLock.withLock({ detachPending && attachedToken == token }) {
                    DispatchQueue.main.async { [self] in
                        detachOnMain(token: token)
                    }
                }
                return rendered
            }

            /// Main thread. Detaches and tears down `wrapper.sublayers` if `token` is still attached without blocking
            /// main on an in-flight `render()`; defers back to main once `render()` finishes if `renderLock` is held.
            func detachOnMain(token: UInt64) {
                dispatchPrecondition(condition: .onQueue(.main))
                guard stateLock.withLock({ attachedToken == token }) else { return }
                if renderLock.try() {
                    detachUnderRenderLockOnMain(token: token)
                    renderLock.unlock()
                    return
                }
                stateLock.withLock {
                    if attachedToken == token { detachPending = true }
                }
                // Close the window where `renderIfAttached` unlocked `renderLock` and checked `detachPending` right
                // before we set it above.
                if renderLock.try() {
                    detachUnderRenderLockOnMain(token: token)
                    renderLock.unlock()
                }
            }

            private func detachUnderRenderLockOnMain(token: UInt64) {
                guard stateLock.withLock({ attachedToken == token }) else { return }
                replaceSublayersOnMain(nil, flush: false)
                stateLock.withLock {
                    attachedToken = nil
                    detachPending = false
                }
            }

            private func replaceSublayersOnMain(_ sublayers: [CALayer]?, flush: Bool) {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                let detached = wrapper?.sublayers ?? []
                wrapper?.sublayers = sublayers
                detached.forEach(Frame.tearDown)
                CATransaction.commit()
                if flush { CATransaction.flush() }
            }

            #if TESTING
                var hasAttachedFrameForTesting: Bool {
                    stateLock.withLock { attachedToken != nil } || !(wrapper?.sublayers ?? []).isEmpty
                }
            #endif

            /// Encodes a render of the wrapper's committed tree on `queue`, without waiting for it.
            private func render() -> Bool {
                guard let clear = clear() else { return false }
                lastClear = clear
                renderer.beginFrame(atTime: CACurrentMediaTime(), timeStamp: nil)
                renderer.addUpdate(pixelBounds)
                renderer.render()
                renderer.endFrame()
                return true
            }

            func readback(on completionQueue: DispatchQueue, completion: @escaping (Readback) -> Void) {
                // Command buffers on one queue complete in order, so this empty buffer completes after the render.
                guard let fence = queue.makeCommandBuffer() else {
                    completionQueue.async { completion(.failed) }
                    return
                }
                let clear = lastClear
                fence.addCompletedHandler { [self] buffer in
                    let failed = buffer.error != nil || clear?.status != .completed
                    completionQueue.async {
                        completion(failed ? .failed : self.copyPixels())
                    }
                }
                fence.commit()
            }

            /// Main thread. Attaches a small tree with the content kinds UI screens use, before `renderWarmUpAndWait`
            /// compiles the renderer's pipelines off-main.
            func attachWarmUpTreeOnMain() {
                dispatchPrecondition(condition: .onQueue(.main))
                prepareWrapperOnMain()
                replaceSublayersOnMain([Self.warmUpTree()], flush: true)
            }

            /// Off-main. Runs the warm-up render and waits for the GPU so the renderer's pipelines exist before the
            /// first capture, without committing any `CATransaction`.
            func renderWarmUpAndWait() {
                if render(), let fence = queue.makeCommandBuffer() {
                    fence.commit()
                    fence.waitUntilCompleted()
                }
            }

            func detachWarmUpTreeOnMain() {
                dispatchPrecondition(condition: .onQueue(.main))
                guard wrapper != nil else { return }
                replaceSublayersOnMain(nil, flush: false)
            }

            private func clear() -> MTLCommandBuffer? {
                let pass = MTLRenderPassDescriptor()
                pass.colorAttachments[0].texture = texture
                pass.colorAttachments[0].loadAction = .clear
                pass.colorAttachments[0].storeAction = .store
                pass.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 0)
                guard let buffer = queue.makeCommandBuffer(), let encoder = buffer.makeRenderCommandEncoder(descriptor: pass) else { return nil }
                encoder.endEncoding()
                buffer.commit()
                return buffer
            }

            private func copyPixels() -> Readback {
                let width = texture.width, height = texture.height
                guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                              space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: Self.bgraBitmapInfo),
                    let data = context.data
                else { return .failed }
                texture.getBytes(data, bytesPerRow: context.bytesPerRow, from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0)
                // The scan stops at the first painted pixel, which is usually the first one.
                guard !Self.isBlank(data, width: width, height: height, bytesPerRow: context.bytesPerRow) else { return .blank }
                Self.flipRows(data, height: height, bytesPerRow: context.bytesPerRow)
                return context.makeImage().map(Readback.image) ?? .failed
            }

            private static func isBlank(_ data: UnsafeMutableRawPointer, width: Int, height: Int, bytesPerRow: Int) -> Bool {
                for row in 0 ..< height {
                    let pixels = (data + row * bytesPerRow).assumingMemoryBound(to: UInt32.self)
                    // BGRA little-endian: alpha is the top byte.
                    for column in 0 ..< width where pixels[column] & 0xFF00_0000 != 0 {
                        return false
                    }
                }
                return true
            }

            private static func flipRows(_ data: UnsafeMutableRawPointer, height: Int, bytesPerRow: Int) {
                let temp = UnsafeMutableRawPointer.allocate(byteCount: bytesPerRow, alignment: 16)
                defer { temp.deallocate() }
                for row in 0 ..< height / 2 {
                    let top = data + row * bytesPerRow, bottom = data + (height - 1 - row) * bytesPerRow
                    memcpy(temp, top, bytesPerRow)
                    memcpy(top, bottom, bytesPerRow)
                    memcpy(bottom, temp, bytesPerRow)
                }
            }

            private static func warmUpTree() -> CALayer {
                let root = CALayer()
                root.frame = CGRect(x: 0, y: 0, width: 96, height: 96)
                root.backgroundColor = UIColor.red.cgColor

                let rounded = CALayer()
                rounded.frame = CGRect(x: 8, y: 8, width: 40, height: 40)
                rounded.backgroundColor = UIColor.blue.cgColor
                rounded.cornerRadius = 8
                rounded.borderWidth = 1
                rounded.borderColor = UIColor.black.cgColor
                rounded.masksToBounds = true
                rounded.opacity = 0.9

                let image = CALayer()
                image.frame = CGRect(x: 2, y: 2, width: 20, height: 20)
                image.contents = warmUpImage()
                image.contentsGravity = .resizeAspectFill
                rounded.addSublayer(image)

                let gradient = CAGradientLayer()
                gradient.frame = CGRect(x: 52, y: 8, width: 36, height: 36)
                gradient.colors = [UIColor.white.cgColor, UIColor.green.cgColor]

                let shape = CAShapeLayer()
                shape.frame = CGRect(x: 8, y: 52, width: 36, height: 36)
                shape.path = CGPath(ellipseIn: CGRect(x: 0, y: 0, width: 36, height: 36), transform: nil)
                shape.fillColor = UIColor.yellow.cgColor

                let shadow = CALayer()
                shadow.frame = CGRect(x: 52, y: 52, width: 36, height: 36)
                shadow.backgroundColor = UIColor.white.cgColor
                shadow.shadowOpacity = 0.3
                shadow.shadowRadius = 4
                shadow.transform = CATransform3DMakeRotation(0.1, 0, 0, 1)

                for layer in [rounded, gradient, shape, shadow] {
                    root.addSublayer(layer)
                }
                return root
            }

            private static func warmUpImage() -> CGImage? {
                guard let context = CGContext(data: nil, width: 8, height: 8, bitsPerComponent: 8, bytesPerRow: 0,
                                              space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: bgraBitmapInfo)
                else { return nil }
                context.setFillColor(UIColor.orange.cgColor)
                context.fill(CGRect(x: 0, y: 0, width: 8, height: 8))
                return context.makeImage()
            }

            /// Any thread.
            static func make(_ key: TargetKey, device: MTLDevice, queue: MTLCommandQueue) -> Target? {
                let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: key.width, height: key.height, mipmapped: false)
                descriptor.storageMode = .shared
                descriptor.usage = [.renderTarget, .shaderRead]
                guard let texture = device.makeTexture(descriptor: descriptor) else { return nil }
                return Target(texture: texture, queue: queue, scale: key.scale)
            }
        }

        struct TargetKey: Hashable {
            let width: Int
            let height: Int
            let scale: CGFloat

            init(size: CGSize, scale: CGFloat) {
                width = Int((size.width * scale).rounded(.up))
                height = Int((size.height * scale).rounded(.up))
                self.scale = scale
            }
        }
    }
#endif
