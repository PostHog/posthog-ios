#if os(iOS) && canImport(Metal) && (!SWIFT_PACKAGE || SessionReplay)
    import Foundation
    @testable import PostHog
    import QuartzCore
    import Testing

    @Suite("Mirror node conversion")
    struct PostHogMirrorNodeConvertTest {
        /// SplitMix64, so a failing tree can be rebuilt from its seed.
        private struct Random {
            var state: UInt64

            mutating func next() -> UInt64 {
                state &+= 0x9E37_79B9_7F4A_7C15
                var value = state
                value = (value ^ (value >> 30)) &* 0xBF58_476D_1CE4_E5B9
                value = (value ^ (value >> 27)) &* 0x94D0_49BB_1331_11EB
                return value ^ (value >> 31)
            }

            mutating func value(_ lower: CGFloat, _ upper: CGFloat) -> CGFloat {
                lower + (upper - lower) * CGFloat(next() % 1_000_000) / 1_000_000
            }

            mutating func chance(_ probability: Double) -> Bool {
                Double(next() % 1000) / 1000 < probability
            }
        }

        struct Features: OptionSet {
            let rawValue: Int
            static let transforms3D = Features(rawValue: 1 << 0)
            static let depth = Features(rawValue: 1 << 1)
            static let sublayerTransforms = Features(rawValue: 1 << 2)
            static let flipped = Features(rawValue: 1 << 3)
            static let transformLayers = Features(rawValue: 1 << 4)
            static let masks = Features(rawValue: 1 << 5)
            static let all: Features = [.transforms3D, .depth, .sublayerTransforms, .flipped, .transformLayers, .masks]
        }

        /// Gives `layer` and `node` the same random geometry.
        private static func randomize(_ layer: CALayer, _ node: MirrorNode, features: Features, random: inout Random) {
            node.bounds = CGRect(x: random.value(-20, 20), y: random.value(-20, 20), width: random.value(1, 200), height: random.value(1, 200))
            node.position = CGPoint(x: random.value(-50, 250), y: random.value(-50, 250))
            if random.chance(0.5) { node.anchorPoint = CGPoint(x: random.value(0, 1), y: random.value(0, 1)) }
            if features.contains(.depth), random.chance(0.2) { node.anchorPointZ = random.value(-30, 30) }
            if features.contains(.depth), random.chance(0.2) { node.zPosition = random.value(-30, 30) }
            switch random.next() % (features.contains(.transforms3D) ? 5 : 2) {
            case 0: break
            case 1:
                node.transform = CATransform3DMakeAffineTransform(CGAffineTransform(rotationAngle: random.value(-3, 3))
                    .scaledBy(x: random.value(0.5, 2), y: random.value(0.5, 2)))
            case 2: node.transform = CATransform3DMakeRotation(random.value(-0.8, 0.8), random.value(-1, 1), random.value(-1, 1), random.value(-1, 1))
            case 3:
                var transform = CATransform3DMakeRotation(random.value(-0.6, 0.6), 0, 1, 0)
                transform.m34 = -1 / random.value(400, 1500)
                node.transform = transform
            default: node.transform = CATransform3DMakeTranslation(random.value(-20, 20), random.value(-20, 20), random.value(-20, 20))
            }
            if features.contains(.sublayerTransforms), random.chance(0.25) {
                var transform = CATransform3DMakeRotation(random.value(-0.5, 0.5), random.value(-1, 1), random.value(-1, 1), 0)
                if random.chance(0.5) { transform.m34 = -1 / random.value(400, 1500) }
                node.sublayerTransform = transform
            }
            if features.contains(.flipped), random.chance(0.2) { node.isGeometryFlipped = true }
            layer.bounds = node.bounds
            layer.position = node.position
            layer.anchorPoint = node.anchorPoint
            layer.anchorPointZ = node.anchorPointZ
            layer.zPosition = node.zPosition
            layer.transform = node.transform
            layer.sublayerTransform = node.sublayerTransform
            layer.isGeometryFlipped = node.isGeometryFlipped
        }

        private static func makeTree(depth: Int, features: Features, random: inout Random, into pairs: inout [(CALayer, MirrorNode)])
            -> (CALayer, MirrorNode)
        {
            let isTransformLayer = features.contains(.transformLayers) && depth > 0 && random.chance(0.2)
            let layer = isTransformLayer ? CATransformLayer() : CALayer()
            let node = MirrorNode(kind: isTransformLayer ? .transform : .plain)
            randomize(layer, node, features: features, random: &random)
            pairs.append((layer, node))
            if depth > 0 {
                for _ in 0 ..< Int(random.next() % 3) + 1 {
                    let (childLayer, childNode) = makeTree(depth: depth - 1, features: features, random: &random, into: &pairs)
                    layer.addSublayer(childLayer)
                    node.addSublayer(childNode)
                }
            }
            if features.contains(.masks), random.chance(0.2) {
                let maskLayer = CALayer(), maskNode = MirrorNode(kind: .plain)
                randomize(maskLayer, maskNode, features: features, random: &random)
                layer.mask = maskLayer
                node.mask = maskNode
                pairs.append((maskLayer, maskNode))
            }
            return (layer, node)
        }

        /// How far apart two rects' edges are; 0 when both are null.
        private static func distance(_ lhs: CGRect, _ rhs: CGRect) -> CGFloat {
            if lhs.isNull || rhs.isNull { return lhs.isNull == rhs.isNull ? 0 : .infinity }
            return max(abs(lhs.minX - rhs.minX), abs(lhs.minY - rhs.minY), abs(lhs.maxX - rhs.maxX), abs(lhs.maxY - rhs.maxY))
        }

        @Test("A node converts a rect to the root as Core Animation converts it on the same layer tree",
              arguments: zip([Features(), .depth, .transforms3D, .sublayerTransforms, .flipped, [.transforms3D, .depth, .sublayerTransforms, .flipped],
                              .transformLayers, .masks, .all, .all], UInt64(1) ... 10))
        func convertMatchesCoreAnimation(features: Features, seed: UInt64) {
            var random = Random(state: seed)
            var compared = 0
            var worst: (distance: CGFloat, detail: String) = (0, "")
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            defer { CATransaction.commit() }
            for _ in 0 ..< 60 {
                let rootLayer = CALayer(), rootNode = MirrorNode(kind: .plain)
                rootNode.bounds = CGRect(x: 0, y: 0, width: 400, height: 800)
                rootLayer.bounds = rootNode.bounds
                if features.contains(.sublayerTransforms), random.chance(0.3) {
                    var perspective = CATransform3DIdentity
                    perspective.m34 = -1 / 800
                    rootNode.sublayerTransform = perspective
                    rootLayer.sublayerTransform = perspective
                }
                var pairs: [(CALayer, MirrorNode)] = []
                for _ in 0 ..< 2 {
                    let (layer, node) = Self.makeTree(depth: 3, features: features, random: &random, into: &pairs)
                    rootLayer.addSublayer(layer)
                    rootNode.addSublayer(node)
                }
                for (layer, node) in pairs {
                    for _ in 0 ..< 4 {
                        let rect = CGRect(x: random.value(-50, 150), y: random.value(-50, 150), width: random.value(0, 100), height: random.value(0, 100))
                        let expected = layer.convert(rect, to: rootLayer), converted = node.convert(rect, to: rootNode)
                        let distance = Self.distance(expected, converted)
                        compared += 1
                        if !(distance <= worst.distance) { worst = (distance, "\(rect): \(expected) vs \(converted)") }
                    }
                }
            }
            #expect(compared > 1000)
            #expect(worst.distance < 0.01, "\(worst.detail)")
        }

        private static let infiniteDepth: CATransform3D = {
            var transform = CATransform3DIdentity
            transform.m44 = .infinity
            return transform
        }()

        @Test("A transform whose projection isn't finite falls back to Core Animation's conversion", arguments: [
            (transform: infiniteDepth, rect: CGRect(x: 10, y: 20, width: 30, height: 40)),
            (transform: CATransform3DMakeScale(1e200, 1e200, 1), rect: CGRect(x: 1e200, y: 1e200, width: 1e200, height: 1e200)),
        ])
        func nonFiniteProjectionFallsBackToCoreAnimation(transform: CATransform3D, rect: CGRect) {
            let rootLayer = CALayer(), childLayer = CALayer(), rootNode = MirrorNode(kind: .plain), childNode = MirrorNode(kind: .plain)
            for (layer, node) in [(rootLayer, rootNode), (childLayer, childNode)] {
                node.bounds = CGRect(x: 0, y: 0, width: 100, height: 100)
                layer.bounds = node.bounds
            }
            childNode.transform = transform
            childLayer.transform = transform
            rootLayer.addSublayer(childLayer)
            rootNode.addSublayer(childNode)

            let expected = childLayer.convert(rect, to: rootLayer), converted = childNode.convert(rect, to: rootNode)
            #expect("\(converted)" == "\(expected)")
            #expect(converted.isNull || converted.isInfinite || converted.size != .zero, "\(expected) vs \(converted)")
        }
    }

    @Suite("Sublayer walk")
    struct PostHogSublayerWalkTest {
        private static func parent(_ names: String...) -> (CALayer, [CALayer]) {
            let parent = CALayer()
            let children = names.map { name -> CALayer in
                let child = CALayer()
                child.name = name
                parent.addSublayer(child)
                return child
            }
            return (parent, children)
        }

        @Test("visits every sublayer when the body removes the later ones")
        func removingSublayersDuringTheWalk() {
            let (parent, children) = Self.parent("a", "b", "c")
            var visited: [String] = []
            parent.forEachSublayer { layer in
                visited.append(layer.name ?? "")
                if layer === children[0] {
                    children[1].removeFromSuperlayer()
                    children[2].removeFromSuperlayer()
                }
            }
            #expect(visited == ["a", "b", "c"])
            #expect(parent.sublayers?.count == 1)
        }

        @Test("visits the sublayers it started with when the body inserts one")
        func insertingASublayerDuringTheWalk() {
            let (parent, children) = Self.parent("a", "b", "c")
            let inserted = CALayer()
            inserted.name = "d"
            var visited: [String] = []
            parent.forEachSublayer { layer in
                visited.append(layer.name ?? "")
                if layer === children[0] { parent.insertSublayer(inserted, at: 0) }
            }
            #expect(visited == ["a", "b", "c"])
            #expect(parent.sublayers?.count == 4)
        }
    }
#endif
