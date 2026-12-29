import AppKit
import QuartzCore

/// A small, continuous warp of the original cel. Neighbouring patches share
/// the displacement at their join. Nothing is cut out or painted over.
final class SpriteRig {
    enum Temperament {
        case calm, bright, sleepy, grumpy

        init(mood: Double, energy: Double) {
            if energy < 26 { self = .sleepy }
            else if mood < -20 { self = .grumpy }
            else if mood > 28 { self = .bright }
            else { self = .calm }
        }

        var inhale: Double {
            switch self {
            case .calm: return 1.75
            case .bright: return 1.42
            case .sleepy: return 2.45
            case .grumpy: return 1.58
            }
        }
    }

    /// Horizontal travel at the two flexible seams, plus tail-tip lift.
    /// In thousandths of a cel, so the same gesture fits every pet size.
    private struct Sway {
        let hem, hair, fin: CGFloat
        init(_ hem: CGFloat = 0, _ hair: CGFloat = 0, _ fin: CGFloat = 0) {
            self.hem = hem
            self.hair = hair
            self.fin = fin
        }
    }

    private struct Patch {
        let layer: CALayer
        let row: Int
        let tail: Bool

        func transform(_ sway: Sway) -> CATransform3D {
            // Knees and neck stay in place. The face is in the rigid top row.
            let offsets: [CGFloat] = [0, 0, sway.hem, sway.hair, 0, 0]
            let rect = layer.contentsRect
            let dx = offsets[row] / 1000
            let shear = (offsets[row + 1] - offsets[row]) / (1000 * rect.height)
            let lift = tail ? sway.fin / (1000 * rect.width) : 0
            return CATransform3DMakeAffineTransform(CGAffineTransform(
                a: 1, b: lift, c: shear, d: 1, tx: dx * layer.bounds.width / rect.width, ty: 0
            ))
        }
    }

    let surface = CALayer()
    private let patches: [Patch]
    private let pupils = [CALayer(), CALayer()]
    private var active = false
    private var gaze = CGPoint.zero

    init(size: CGFloat) {
        surface.frame = CGRect(x: 0, y: 0, width: size, height: size)
        surface.contentsGravity = .resizeAspect
        surface.minificationFilter = .trilinear
        var pieces = [Patch]()
        // macOS CALayer.contentsRect is bottom-up on an unflipped layer.
        let rows: [CGFloat] = [0, 0.125, 0.25, 0.375, 0.5, 1]
        for row in 0..<(rows.count - 1) {
            for tail in [false, true] {
                let rect = CGRect(x: tail ? 0.6875 : 0, y: rows[row],
                                  width: tail ? 0.3125 : 0.6875, height: rows[row + 1] - rows[row])
                let patch = CALayer()
                patch.anchorPoint = .zero
                patch.frame = rect.applying(CGAffineTransform(scaleX: size, y: size))
                patch.contentsRect = rect
                patch.minificationFilter = .trilinear
                patch.edgeAntialiasingMask = []
                surface.addSublayer(patch)
                pieces.append(Patch(layer: patch, row: row, tail: tail))
            }
        }
        patches = pieces
        for pupil in pupils {
            let mask = CAGradientLayer()
            mask.type = .radial
            mask.startPoint = CGPoint(x: 0.5, y: 0.5)
            mask.endPoint = CGPoint(x: 1, y: 1)
            mask.colors = [NSColor.black.cgColor, NSColor.black.cgColor, NSColor.clear.cgColor]
            mask.locations = [0, 0.88, 1]
            pupil.mask = mask
            pupil.minificationFilter = .trilinear
            surface.addSublayer(pupil)
        }
    }

    func configure(state: String, tone: Temperament, enabled: Bool) {
        let resting = ["idle", "hum", "listen", "sit", "breathe", "talk", "headpat"].contains(state)
        active = enabled && (resting || ["walk", "run", "carry", "jump", "land", "drag", "swim", "fall"].contains(state))
        for patch in patches {
            patch.layer.removeAllAnimations()
            patch.layer.transform = CATransform3DIdentity
        }
        guard active else { return }
        if resting {
            let lift: CGFloat = tone == .bright ? 22 : tone == .sleepy ? 5 : 12
            sway([Sway(), Sway(1, -2, lift), Sway(-2, 3, -lift / 2), Sway()],
                 duration: tone.inhale * 2.6, repeating: true)
        } else if ["walk", "run", "carry", "swim"].contains(state) {
            let stride = state == "run" ? 0.36 : state == "swim" ? 0.85 : 0.66
            sway([Sway(), Sway(9, 4, -18), Sway(2, 12, 2), Sway(-5, -2, 16), Sway()],
                 duration: stride, repeating: true)
        } else if state == "fall" {
            sway([Sway(), Sway(-5, 8, 26), Sway(4, -3, 13), Sway()], duration: 0.48)
        }
    }

    func draw(_ image: CGImage, state: String, frame: Int) {
        surface.contents = active ? nil : image
        for patch in patches { patch.layer.contents = active ? image : nil }
        // These are the open irises in the original 384px drawings. A soft
        // window samples the same cel; lashes, hair and cheeks stay put.
        let centers: [CGPoint]
        if active && frame == 0 && (state == "idle" || state == "hum") {
            centers = [CGPoint(x: 154, y: 149), CGPoint(x: 205, y: 149)]
        } else if active && frame == 0 && state == "listen" {
            centers = [CGPoint(x: 165, y: 152), CGPoint(x: 217, y: 145)]
        } else {
            for pupil in pupils { pupil.contents = nil }
            return
        }
        let unit = surface.bounds.width / 384
        for (pupil, point) in zip(pupils, centers) {
            pupil.frame = CGRect(x: (point.x - 13) * unit, y: (384 - point.y - 13) * unit,
                                 width: 26 * unit, height: 26 * unit)
            pupil.mask?.frame = pupil.bounds
            pupil.contents = image
        }
        aim(gaze)
    }

    func aim(_ target: CGPoint) {
        gaze = target
        let scale = 1 / surface.bounds.width
        for pupil in pupils where pupil.contents != nil {
            let rect = pupil.frame.applying(CGAffineTransform(scaleX: scale, y: scale))
            pupil.contentsRect = rect.offsetBy(dx: -target.x * 2.15 / 384, dy: -target.y * 0.85 / 384)
        }
    }

    /// Invert the very same presentation transforms used to render her.
    /// A moving tail remains touchable all the way to its white outline.
    func sourcePoint(_ point: CGPoint, from root: CALayer?) -> CGPoint {
        let art = surface.presentation() ?? surface
        let local = art.convert(point, from: art === surface ? root : root?.presentation())
        let size = surface.bounds.width
        if active, let parts = art.sublayers {
            for part in parts.prefix(patches.count) {
                let p = part.convert(local, from: art)
                if part.bounds.contains(p) {
                    return CGPoint(x: part.contentsRect.minX + p.x / size, y: part.contentsRect.minY + p.y / size)
                }
            }
        }
        return CGPoint(x: local.x / size, y: local.y / size)
    }

    func takeOff(crouch: Double, flight: Double) {
        let duration = crouch + flight
        let lift = crouch / duration
        sway([Sway(), Sway(-5, 1, 24), Sway(11, 15, -31), Sway(6, 10, 11), Sway(-3, 4, 20)],
             duration: duration, times: [0, lift * 0.8, lift + 0.09, lift + 0.36, 1])
    }

    func catchUp(strength: CGFloat) {
        let lift = strength * 25
        sway([Sway(), Sway(6, -3, lift), Sway(-5, 9, -lift / 2), Sway(1, -2, 4), Sway()], duration: 0.52)
    }

    func drag(_ angle: CGFloat) {
        guard active else { return }
        let lag = Sway(-angle * 49, -angle * 29, angle * 46)
        for patch in patches { patch.layer.transform = patch.transform(lag) }
    }

    private func sway(_ poses: [Sway], duration: Double, times: [Double]? = nil, repeating: Bool = false) {
        guard active else { return }
        for patch in patches where patch.tail || (1...3).contains(patch.row) {
            let animation = CAKeyframeAnimation(keyPath: "transform")
            animation.values = poses.map { NSValue(caTransform3D: patch.transform($0)) }
            animation.keyTimes = times?.map { NSNumber(value: $0) }
            animation.duration = duration
            animation.timingFunctions = Array(repeating: CAMediaTimingFunction(name: .easeInEaseOut), count: poses.count - 1)
            if repeating { animation.repeatCount = .infinity }
            patch.layer.add(animation, forKey: repeating ? "sway" : "inertia")
        }
    }
}
