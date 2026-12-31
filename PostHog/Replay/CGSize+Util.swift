//
//  CGSize+Util.swift
//  PostHog
//
//  Created by Manoel Aranda Neto on 24.07.24.
//

#if os(iOS)
    import Foundation

    extension CGSize {
        func hasSize() -> Bool {
            if width == 0 || height == 0 {
                return false
            }
            return true
        }
    }

    extension CGPoint {
        var isNaN: Bool { x.isNaN || y.isNaN }
    }

    extension CGRect {
        var isNaN: Bool { origin.isNaN || size.width.isNaN || size.height.isNaN }
        var isFinite: Bool { origin.x.isFinite && origin.y.isFinite && size.width.isFinite && size.height.isFinite }
    }
#endif
