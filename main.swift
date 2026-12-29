// DockGlimpse
//
// Dockを隠していても、通知バッジのあるアプリだけ画面の辺から
// 赤いピンが見切れて見えるようにする常駐アプリ。
//
// 仕組み: DockプロセスのAccessibilityツリーから各タイルの
// AXStatusLabel（バッジ文字列）とフレームを読み、バッジのある
// タイルの位置に合わせて画面の辺へピンを描く透明オーバーレイ。
// 読むのはDockタイルのアプリ名／バッジ／位置だけで、ネットワークなし。
//
// 下・左・右Dock対応。

import AppKit
import ApplicationServices
import ServiceManagement

let debugMode = CommandLine.arguments.contains("--debug")
    || CommandLine.arguments.contains("--debug-live")

struct BadgedTile {
    // すべてCocoa座標（左下原点）
    let frame: NSRect
    let badge: String
    // バッジの変化をタイルごとに追うための識別子（アプリ名）
    let id: String
    // アプリ本体のURL（アイコンの色を取るため。取れないこともある）
    let appURL: URL?
}

// ピンごとの色（アプリのアイコンから抽出）。Equatableに保つため成分で持つ。
struct PinRGB: Equatable {
    let r: CGFloat
    let g: CGFloat
    let b: CGFloat
    var nsColor: NSColor { NSColor(srgbRed: r, green: g, blue: b, alpha: 1) }
}

func axValue(_ element: AXUIElement, _ attribute: String) -> AnyObject? {
    var value: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success else {
        return nil
    }
    return value
}

func axPoint(_ element: AXUIElement, _ attribute: String) -> CGPoint? {
    guard let raw = axValue(element, attribute),
          CFGetTypeID(raw) == AXValueGetTypeID() else { return nil }
    var point = CGPoint.zero
    guard AXValueGetValue(raw as! AXValue, .cgPoint, &point) else { return nil }
    return point
}

func axSize(_ element: AXUIElement, _ attribute: String) -> CGSize? {
    guard let raw = axValue(element, attribute),
          CFGetTypeID(raw) == AXValueGetTypeID() else { return nil }
    var size = CGSize.zero
    guard AXValueGetValue(raw as! AXValue, .cgSize, &size) else { return nil }
    return size
}

// DockタイルのAX要素はキャッシュし、普段のポーリングでは
// バッジと位置だけを読む。要素一覧の再取得は10秒ごと。
var cachedTileElements: [AXUIElement] = []
var lastTileCacheRefresh = Date.distantPast
var cachedDockPID: pid_t = 0

func collectTileElements(from element: AXUIElement, depth: Int, into elements: inout [AXUIElement]) {
    guard depth < 6 else { return }
    if let role = axValue(element, kAXRoleAttribute as String) as? String,
       role.contains("DockItem") {
        // アプリのタイルだけを対象にする。Handoff等のタイルは
        // AXStatusLabelに端末IDやbundle IDが入るため除外される
        let subrole = axValue(element, kAXSubroleAttribute as String) as? String
        if debugMode {
            let title = axValue(element, kAXTitleAttribute as String) as? String ?? ""
            print("dock item title=\(title) subrole=\(subrole ?? "-")")
        }
        if subrole == nil || subrole == "AXApplicationDockItem" {
            elements.append(element)
        }
    }
    if let children = axValue(element, kAXChildrenAttribute as String) as? [AXUIElement] {
        for child in children {
            collectTileElements(from: child, depth: depth + 1, into: &elements)
        }
    }
}

func refreshTileCacheIfNeeded() {
    let dock = NSRunningApplication.runningApplications(
        withBundleIdentifier: "com.apple.dock").first
    // Dockが再起動したらPIDが変わるので、10秒待たずに取り直す
    let dockRestarted = dock?.processIdentifier != cachedDockPID
    guard dockRestarted
        || Date().timeIntervalSince(lastTileCacheRefresh) > 10 else { return }
    lastTileCacheRefresh = Date()
    cachedDockPID = dock?.processIdentifier ?? 0
    guard let dock else {
        cachedTileElements = []
        return
    }
    var elements: [AXUIElement] = []
    collectTileElements(from: AXUIElementCreateApplication(dock.processIdentifier),
                        depth: 0, into: &elements)
    cachedTileElements = elements
}

func currentBadgedTiles() -> [BadgedTile] {
    refreshTileCacheIfNeeded()
    let primaryMaxY = NSScreen.screens.first?.frame.maxY ?? 0
    return cachedTileElements.compactMap { element in
        let badge = (axValue(element, "AXStatusLabel") as? String)?
            .trimmingCharacters(in: .whitespaces) ?? ""
        // Handoffタイルのようにbundle IDがバッジ文字列に入る場合は対象外
        let isBundleIDLike = badge.range(
            of: "^[a-z0-9-]+(\\.[a-z0-9-]+){2,}$",
            options: [.regularExpression, .caseInsensitive]) != nil
        guard !badge.isEmpty, badge != "0", !isBundleIDLike,
              let position = axPoint(element, kAXPositionAttribute as String),
              let size = axSize(element, kAXSizeAttribute as String),
              size.width > 0 else { return nil }
        let title = axValue(element, kAXTitleAttribute as String) as? String ?? ""
        let appURL = axValue(element, kAXURLAttribute as String) as? URL
        if debugMode {
            print("tile title=\(title) badge='\(badge)' url=\(appURL?.path ?? "-") pos=\(position) size=\(size)")
        }
        // AXは主画面左上原点・y下向き、Cocoaは左下原点・y上向き
        let topY = primaryMaxY - position.y
        let frame = NSRect(x: position.x, y: topY - size.height,
                           width: size.width, height: size.height)
        let id = title.isEmpty ? "\(position.x),\(position.y)" : title
        return BadgedTile(frame: frame, badge: badge, id: id, appURL: appURL)
    }
}

final class DotView: NSView {
    enum Edge: Equatable { case bottom, left, right }
    struct Pin: Equatable {
        let id: String
        let point: NSPoint
        let edge: Edge
        let badge: String
        let appColor: PinRGB?
        let bounceStart: Date?
        let popStart: Date?
    }
    static let bounceDuration: TimeInterval = 0.55
    static let popDuration: TimeInterval = 0.5
    // スプリングの応答（秒）。減衰比1.0（行き過ぎなし）で使う。
    static let transitionResponse: TimeInterval = 0.35

    enum TransitionMode: String {
        case none, fade, slide, fadeSlide
        var includesFade: Bool { self == .fade || self == .fadeSlide }
        var includesSlide: Bool { self == .slide || self == .fadeSlide }
    }

    // トランジション中のピンも含めた描画対象。消えるピンは終わるまで残す。
    // 表示率（0=消えた状態、1=通常表示）をスプリングで動かし、
    // 途中で目標が反転しても現在の値と速度をそのまま引き継ぐ。
    private struct RenderedPin {
        var pin: Pin
        var visibility: CGFloat
        var velocity: CGFloat
        var target: CGFloat
        // ポインタ接近時のフェード（トランジションとは独立に掛ける）
        var hoverAlpha: CGFloat = 1
        var hoverVelocity: CGFloat = 0
        var hoverTarget: CGFloat = 1
        var hoverHidden = false
    }
    private var rendered: [RenderedPin] = []

    var pins: [Pin] = [] {
        didSet { if pins != oldValue { updateRendered() } }
    }
    var showCount = true { didSet { if showCount != oldValue { needsDisplay = true } } }
    var opacity: CGFloat = 1 { didSet { if opacity != oldValue { needsDisplay = true } } }
    var pinColor: NSColor = .systemRed { didSet { needsDisplay = true } }
    // アプリのアイコンの色をピンごとに使う（取れないアプリはpinColor）
    var useAppColor = false { didSet { needsDisplay = true } }
    // ピンに薄い黒の縁取りを付けるか（色によらず、オプトイン）
    var pinBorder = false { didSet { needsDisplay = true } }
    // ピンの頭にネコ耳を付ける
    var catEars = false { didSet { needsDisplay = true } }

    private func effectiveColor(for pin: Pin) -> NSColor {
        if useAppColor, let appColor = pin.appColor { return appColor.nsColor }
        return pinColor
    }
    var reduceMotion = false { didSet { needsDisplay = true } }
    var hideNearPointer = true { didSet { updateHoverTargets() } }
    // ビュー座標でのポインタ位置。画面外の画面では遠い値が入る。
    var pointerLocation: NSPoint? { didSet { updateHoverTargets() } }
    var transitionMode: TransitionMode = .fade {
        didSet {
            if transitionMode != oldValue, transitionMode == .none {
                // なしにしたら進行中のトランジションを即座に終わらせる
                rendered = rendered.compactMap {
                    $0.target > 0
                        ? RenderedPin(pin: $0.pin, visibility: 1, velocity: 0, target: 1)
                        : nil
                }
            }
            needsDisplay = true
        }
    }

    // 視差効果を減らす設定ではスライドをフェードに置き換える
    private var effectiveTransitionMode: TransitionMode {
        if reduceMotion, transitionMode.includesSlide { return .fade }
        return transitionMode
    }

    var isTransitioning: Bool {
        rendered.contains {
            $0.visibility != $0.target || $0.velocity != 0
                || $0.hoverAlpha != $0.hoverTarget || $0.hoverVelocity != 0
        }
    }

    // ピンの頭の中心。ポインタとの距離判定に使う。
    private func pinCenter(_ pin: Pin) -> NSPoint {
        let offset: CGFloat = showCount ? 19 : 5
        switch pin.edge {
        case .bottom: return NSPoint(x: pin.point.x, y: pin.point.y + offset)
        case .left: return NSPoint(x: pin.point.x + offset, y: pin.point.y)
        case .right: return NSPoint(x: pin.point.x - offset, y: pin.point.y)
        }
    }

    // ポインタが半径45pt以内に入ったピンだけ隠し、65ptより離れたら戻す。
    // 境界のヒステリシスでチカチカさせない。
    private func updateHoverTargets() {
        var changed = false
        for index in rendered.indices {
            guard hideNearPointer, let pointer = pointerLocation else {
                if rendered[index].hoverTarget != 1 { changed = true }
                rendered[index].hoverHidden = false
                rendered[index].hoverTarget = 1
                continue
            }
            let center = pinCenter(rendered[index].pin)
            let distance = hypot(pointer.x - center.x, pointer.y - center.y)
            if rendered[index].hoverHidden {
                if distance > 65 { rendered[index].hoverHidden = false }
            } else if distance < 45 {
                rendered[index].hoverHidden = true
            }
            let target: CGFloat = rendered[index].hoverHidden ? 0 : 1
            if rendered[index].hoverTarget != target {
                rendered[index].hoverTarget = target
                changed = true
            }
        }
        if changed { needsDisplay = true }
    }

    // 減衰比1.0のスプリングを1フレーム進める
    func advanceTransitions(dt: TimeInterval) {
        let omega = 2 * Double.pi / Self.transitionResponse
        let steps = 4
        let h = CGFloat(dt) / CGFloat(steps)
        for index in rendered.indices {
            for _ in 0..<steps {
                let displacement = rendered[index].visibility - rendered[index].target
                let acceleration = -CGFloat(omega * omega) * displacement
                    - 2 * CGFloat(omega) * rendered[index].velocity
                rendered[index].velocity += acceleration * h
                rendered[index].visibility += rendered[index].velocity * h
            }
            if abs(rendered[index].visibility - rendered[index].target) < 0.001,
               abs(rendered[index].velocity) < 0.01 {
                rendered[index].visibility = rendered[index].target
                rendered[index].velocity = 0
            }
            for _ in 0..<steps {
                let displacement = rendered[index].hoverAlpha - rendered[index].hoverTarget
                let acceleration = -CGFloat(omega * omega) * displacement
                    - 2 * CGFloat(omega) * rendered[index].hoverVelocity
                rendered[index].hoverVelocity += acceleration * h
                rendered[index].hoverAlpha += rendered[index].hoverVelocity * h
            }
            if abs(rendered[index].hoverAlpha - rendered[index].hoverTarget) < 0.001,
               abs(rendered[index].hoverVelocity) < 0.01 {
                rendered[index].hoverAlpha = rendered[index].hoverTarget
                rendered[index].hoverVelocity = 0
            }
        }
        rendered.removeAll { $0.target == 0 && $0.visibility == 0 && $0.velocity == 0 }
    }

    private func updateRendered() {
        var next: [RenderedPin] = []
        var newIDs: Set<String> = []
        for pin in pins {
            if var existing = rendered.first(where: { $0.pin.id == pin.id }) {
                existing.pin = pin
                existing.target = 1
                if transitionMode == .none {
                    existing.visibility = 1
                    existing.velocity = 0
                }
                next.append(existing)
            } else {
                newIDs.insert(pin.id)
                next.append(RenderedPin(pin: pin,
                                        visibility: transitionMode == .none ? 1 : 0,
                                        velocity: 0, target: 1))
            }
        }
        for var existing in rendered where !pins.contains(where: { $0.id == existing.pin.id }) {
            if transitionMode == .none { continue }
            existing.target = 0
            next.append(existing)
        }
        rendered = next
        updateHoverTargets()
        // 新規ピンはポインタの近くに現れても一瞬見せない
        for index in rendered.indices
        where rendered[index].hoverHidden && newIDs.contains(rendered[index].pin.id) {
            rendered[index].hoverAlpha = 0
            rendered[index].hoverVelocity = 0
        }
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        for renderedPin in rendered {
            let pin = renderedPin.pin
            let visibility = min(1, max(0, renderedPin.visibility))
            guard visibility > 0 else { continue }
            let hoverAlpha = min(1, max(0, renderedPin.hoverAlpha))
            guard hoverAlpha > 0 else { continue }
            let pinAlpha = (effectiveTransitionMode.includesFade ? visibility : 1) * hoverAlpha
            // スライドでは表示率に応じて画面の辺の外へ退避させる。
            // 退避量はピンの全長（頭22+隙間8、▼は10）＋余白2。
            let slide: NSPoint
            if effectiveTransitionMode.includesSlide {
                let distance = (1 - visibility) * (showCount ? 32 : 12)
                switch pin.edge {
                case .bottom: slide = NSPoint(x: 0, y: -distance)
                case .left: slide = NSPoint(x: -distance, y: 0)
                case .right: slide = NSPoint(x: distance, y: 0)
                }
            } else {
                slide = .zero
            }
            // 不透明で描いたピンを透明レイヤーとして一括で薄くする。
            // 部品ごとにalphaを付けると、頭と先端の重なった部分だけ
            // 二重に塗られて濃くなる。
            // フェードの濃さもここに掛ける。
            NSGraphicsContext.saveGraphicsState()
            let cgContext = NSGraphicsContext.current?.cgContext
            cgContext?.setAlpha(opacity * pinAlpha)
            cgContext?.beginTransparencyLayer(auxiliaryInfo: nil)
            let bounce = bounce(for: pin)
            let pop = pop(for: pin)
            let scale = bounce.scale * pop.scale
            if showCount {
                // 件数は辺によらず正立させる。ピンの頭は常に横長カプセルで、
                // 桁が増えたら画面中央側へ伸びる。
                // 跳ねるときは先端を支点に拡大し、画面中央側へ跳ぶ。
                NSGraphicsContext.saveGraphicsState()
                let transform = NSAffineTransform()
                transform.translateX(by: pin.point.x + bounce.offset.x + slide.x,
                                     yBy: pin.point.y + bounce.offset.y + slide.y)
                transform.scaleX(by: scale, yBy: scale)
                transform.translateX(by: -pin.point.x, yBy: -pin.point.y)
                transform.concat()
                drawPin(pin)
                NSGraphicsContext.restoreGraphicsState()
            } else {
                // ▼は文字がないので、辺ごとに回転して描く。
                // ローカル座標では原点が辺上の点、+yが画面中央向き。
                NSGraphicsContext.saveGraphicsState()
                let transform = NSAffineTransform()
                transform.translateX(by: pin.point.x + bounce.offset.x + slide.x,
                                     yBy: pin.point.y + bounce.offset.y + slide.y)
                switch pin.edge {
                case .bottom: break
                case .left: transform.rotate(byDegrees: -90)
                case .right: transform.rotate(byDegrees: 90)
                }
                transform.scaleX(by: scale, yBy: scale)
                transform.concat()
                drawTriangle(x: 0, color: effectiveColor(for: pin))
                NSGraphicsContext.restoreGraphicsState()
            }
            if let ring = pop.ring {
                // 新規バッジの波紋: ピンの頭を中心に広がって消える
                let center: NSPoint
                let headOffset: CGFloat = showCount ? 19 : 5
                switch pin.edge {
                case .bottom: center = NSPoint(x: pin.point.x, y: pin.point.y + headOffset)
                case .left: center = NSPoint(x: pin.point.x + headOffset, y: pin.point.y)
                case .right: center = NSPoint(x: pin.point.x - headOffset, y: pin.point.y)
                }
                effectiveColor(for: pin).withAlphaComponent(ring.alpha).setStroke()
                let path = NSBezierPath(ovalIn: NSRect(
                    x: center.x - ring.radius, y: center.y - ring.radius,
                    width: ring.radius * 2, height: ring.radius * 2))
                path.lineWidth = 2
                path.stroke()
            }
            cgContext?.endTransparencyLayer()
            NSGraphicsContext.restoreGraphicsState()
        }
    }

    // 新規バッジ（0→n）のポップ: 先端を支点に小さく現れて
    // 行き過ぎずに収まり、波紋が広がる。
    private func pop(for pin: Pin) -> (scale: CGFloat,
                                        ring: (radius: CGFloat, alpha: CGFloat)?) {
        guard !reduceMotion, let start = pin.popStart else { return (1, nil) }
        let t = Date().timeIntervalSince(start) / Self.popDuration
        guard t >= 0, t < 1 else { return (1, nil) }
        // 勢いのない出現では行き過ぎさせない（減衰比1.0のスプリング曲線）
        let omega = 2 * Double.pi / 0.35
        let elapsed = t * Self.popDuration
        let eased = 1 - (1 + omega * elapsed) * exp(-omega * elapsed)
        let scale = 0.6 + 0.4 * CGFloat(eased)
        let ring = (radius: 10 + 16 * CGFloat(t), alpha: 0.6 * CGFloat(1 - t))
        return (scale, ring)
    }

    // バッジ変化時の跳ね: 大きく1回、小さく1回、画面中央側へ跳ぶ。
    // あわせて少し拡大する。終わっていれば無変換。
    private func bounce(for pin: Pin) -> (offset: NSPoint, scale: CGFloat) {
        guard !reduceMotion, let start = pin.bounceStart else { return (.zero, 1) }
        let t = Date().timeIntervalSince(start) / Self.bounceDuration
        guard t >= 0, t < 1 else { return (.zero, 1) }
        let hop: CGFloat
        if t < 0.55 {
            hop = 8 * CGFloat(sin(Double.pi * t / 0.55))
        } else {
            hop = 4 * CGFloat(sin(Double.pi * (t - 0.55) / 0.45))
        }
        let scale = 1 + 0.18 * CGFloat(sin(Double.pi * t))
        switch pin.edge {
        case .bottom: return (NSPoint(x: 0, y: hop), scale)
        case .left: return (NSPoint(x: hop, y: 0), scale)
        case .right: return (NSPoint(x: -hop, y: 0), scale)
        }
    }

    private func drawTriangle(x: CGFloat, color: NSColor) {
        // ▼: 上辺が広く、下端の一点でアプリ位置を指す
        color.setFill()
        let path = NSBezierPath()
        if catEars {
            // ネコ耳モードでは▼の代わりに、小さい●のボブテイル
            path.appendOval(in: NSRect(x: x - 4, y: 2, width: 8, height: 8))
        } else {
            path.move(to: NSPoint(x: x - 6, y: 10))
            path.line(to: NSPoint(x: x + 6, y: 10))
            path.line(to: NSPoint(x: x, y: 2))
            path.close()
        }
        path.fill()
        if pinBorder {
            NSColor.black.withAlphaComponent(0.2).setStroke()
            path.lineWidth = 1
            path.stroke()
        }
    }

    // 頭の上側の左右に付くネコ耳。垂直から42°開いて円周に沿わせ、
    // 付け根は円の内側へ食い込ませて隙間を作らない（先端と同じ重ね方）。
    // growは縁取り用の拡大分。
    private func catEarPaths(headRect: NSRect, grow: CGFloat) -> [NSBezierPath] {
        let radius = headRect.height / 2
        let center = NSPoint(x: headRect.midX, y: headRect.midY)
        // 桁が増えて頭が横に伸びたら、耳も端に寄せる
        let spread = max(0, headRect.width / 2 - radius)
        let angle = 42 * CGFloat.pi / 180
        let earLength: CGFloat = 8 + grow
        let earWidth: CGFloat = 9 + grow * 2
        return [-1, 1].map { side in
            let dir = NSPoint(x: CGFloat(side) * sin(angle), y: cos(angle))
            let tangent = NSPoint(x: CGFloat(side) * cos(angle), y: -sin(angle))
            // 付け根の中心は円周より少し内側
            let base = NSPoint(x: center.x + CGFloat(side) * spread + dir.x * (radius - 3),
                               y: center.y + dir.y * (radius - 3))
            let left = NSPoint(x: base.x - tangent.x * earWidth / 2,
                               y: base.y - tangent.y * earWidth / 2)
            let right = NSPoint(x: base.x + tangent.x * earWidth / 2,
                                y: base.y + tangent.y * earWidth / 2)
            let tip = NSPoint(x: base.x + dir.x * (earLength + 3),
                              y: base.y + dir.y * (earLength + 3))
            // 耳先は少し丸める。先端を制御点にした二次ベジェでつなぐ。
            func pulled(_ from: NSPoint) -> NSPoint {
                let dx = tip.x - from.x, dy = tip.y - from.y
                let length = hypot(dx, dy)
                return NSPoint(x: tip.x - dx / length * 2.5,
                               y: tip.y - dy / length * 2.5)
            }
            let ear = NSBezierPath()
            ear.move(to: left)
            ear.line(to: pulled(left))
            ear.curve(to: pulled(right), controlPoint1: tip, controlPoint2: tip)
            ear.line(to: right)
            ear.close()
            return ear
        }
    }

    private func drawPin(_ pin: Pin) {
        // Google Mapのピン風: カプセル形の頭に件数、一点でアプリ位置を指す。
        // 頭と件数は辺によらず正立させ、桁が増えた分は画面中央側へ伸ばす。
        // （左右Dockで頭を回転させると、件数まで横倒しになるため）
        // 数字以外のバッジ文字列（「•」「NEW」「!」など）もそのまま表示する。
        // 長すぎる文字列だけ省略する。
        let text = pin.badge.count > 8
            ? String(pin.badge.prefix(7)) + "…"
            : pin.badge
        let font = NSFont.boldSystemFont(ofSize: 11)
        // 明るい色（黄色など）では件数を黒にして読めるようにする
        let color = effectiveColor(for: pin)
        let rgb = color.usingColorSpace(.sRGB) ?? color
        let luminance = 0.299 * rgb.redComponent
            + 0.587 * rgb.greenComponent + 0.114 * rgb.blueComponent
        let attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: luminance > 0.65 ? NSColor.black : NSColor.white,
        ]
        let textSize = (text as NSString).size(withAttributes: attrs)
        let headWidth = max(22, textSize.width + 12)
        let headHeight: CGFloat = 22
        let gap: CGFloat = 8  // 画面の辺から頭までの距離

        let headRect: NSRect
        switch pin.edge {
        case .bottom:
            headRect = NSRect(x: pin.point.x - headWidth / 2, y: pin.point.y + gap,
                              width: headWidth, height: headHeight)
        case .left:
            headRect = NSRect(x: pin.point.x + gap, y: pin.point.y - headHeight / 2,
                              width: headWidth, height: headHeight)
        case .right:
            headRect = NSRect(x: pin.point.x - gap - headWidth, y: pin.point.y - headHeight / 2,
                              width: headWidth, height: headHeight)
        }
        // ローカル座標（u=辺方向、v=画面中央向き）から実座標へ
        func local(_ u: CGFloat, _ v: CGFloat) -> NSPoint {
            switch pin.edge {
            case .bottom: return NSPoint(x: pin.point.x + u, y: pin.point.y + v)
            case .left: return NSPoint(x: pin.point.x + v, y: pin.point.y + u)
            case .right: return NSPoint(x: pin.point.x - v, y: pin.point.y + u)
            }
        }
        // 先端。ネコ耳モードではボブテイルになる。
        func tipPath(grow: CGFloat) -> NSBezierPath {
            let path = NSBezierPath()
            if catEars {
                // 小さい●のボブテイル。頭と少し重なる位置に置く。
                let center = local(0, 5)
                let r = 4 + grow
                path.appendOval(in: NSRect(x: center.x - r, y: center.y - r,
                                           width: r * 2, height: r * 2))
            } else {
                path.move(to: local(-5 - grow, gap + 4))
                path.line(to: local(5 + grow, gap + 4))
                path.line(to: local(0, 1 - grow))
            }
            path.close()
            return path
        }
        let tip = tipPath(grow: 0)

        let head = NSBezierPath(roundedRect: headRect, xRadius: headHeight / 2, yRadius: headHeight / 2)
        if pinBorder {
            // 頭と先端を別々にstrokeすると重なりに線が出るため、
            // ひと回り大きい形を先に描いて縁取りにする。
            NSColor.black.withAlphaComponent(0.2).setFill()
            let borderHead = NSBezierPath(
                roundedRect: headRect.insetBy(dx: -1, dy: -1),
                xRadius: headHeight / 2 + 1, yRadius: headHeight / 2 + 1)
            borderHead.fill()
            let borderTip = tipPath(grow: 1)
            borderTip.fill()
            if catEars {
                for ear in catEarPaths(headRect: headRect.insetBy(dx: -1, dy: -1), grow: 1) {
                    ear.fill()
                }
            }
        }
        color.setFill()
        tip.fill()
        head.fill()
        if catEars {
            for ear in catEarPaths(headRect: headRect, grow: 0) {
                ear.fill()
            }
        }

        if catEars {
            // 髭はピンの色で、頬から左右へ2本ずつ。
            let spread = max(0, headWidth / 2 - headHeight / 2)
            func drawWhiskers(lineWidth: CGFloat, color: NSColor) {
                color.setStroke()
                for side in [-1, 1] {
                    for dy in [1, -2] {
                        let whisker = NSBezierPath()
                        let startX = headRect.midX + CGFloat(side) * (spread + 7)
                        whisker.move(to: NSPoint(x: startX, y: headRect.midY + CGFloat(dy)))
                        whisker.line(to: NSPoint(x: startX + CGFloat(side) * 9,
                                                 y: headRect.midY + CGFloat(dy) + (dy > 0 ? 1.5 : -1.5)))
                        whisker.lineWidth = lineWidth
                        whisker.lineCapStyle = .round
                        whisker.stroke()
                    }
                }
            }
            drawWhiskers(lineWidth: 1.5, color: color)
        }
        if !text.isEmpty {
            let textRect = NSRect(x: headRect.midX - textSize.width / 2,
                                  y: headRect.midY - textSize.height / 2,
                                  width: textSize.width, height: textSize.height)
            (text as NSString).draw(in: textRect, withAttributes: attrs)
        }
    }
}


// AXObserverのコールバック。タイルの生成・破棄・選択変化の通知で
// 即座にrefreshする。バッジ自体の変化通知は存在しないため、
// バッジの検知はポーリングが本線。
private func dockAXCallback(observer: AXObserver, element: AXUIElement,
                            notification: CFString, refcon: UnsafeMutableRawPointer?) {
    guard let refcon else { return }
    let delegate = Unmanaged<AppDelegate>.fromOpaque(refcon).takeUnretainedValue()
    delegate.handleDockAXNotification(notification as String)
}

// メニュー文言は ja.lproj / en.lproj の Localizable.strings に分離。
// 対応外の言語では開発リージョン（英語）にフォールバックする。
private func L(_ key: String) -> String {
    NSLocalizedString(key, comment: "")
}

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var windows: [NSWindow] = []
    private var dotViews: [DotView] = []
    private var timer: Timer?
    private var animationTimer: Timer?
    private var breathingTimer: Timer?
    private var axObserver: AXObserver?
    private var observedDockPID: pid_t = 0
    private var observedCacheStamp = Date.distantPast
    private var eventRefreshScheduled = false
    private var statusItem: NSStatusItem?
    private var loginMenuItem: NSMenuItem?
    private var colorMenu: NSMenu?
    // nameは設定保存用の内部キー、表示名はLocalizable.strings側
    private static let colorPresets: [(name: String, key: String, color: NSColor)] = [
        ("赤", "red", .systemRed), ("オレンジ", "orange", .systemOrange),
        ("黄色", "yellow", .systemYellow), ("緑", "green", .systemGreen),
        ("青", "blue", .systemBlue), ("紫", "purple", .systemPurple),
        ("ピンク", "pink", .systemPink), ("グレー", "gray", .systemGray),
    ]
    // バッジ変化の検知用。初回は基準を作るだけで跳ねさせない。
    private var previousBadges: [String: String] = [:]
    private var bounceStarts: [String: Date] = [:]
    // リマインド用。バッジが最後に変わった時刻（タイルごと）
    private var lastBadgeChange: [String: Date] = [:]
    // リマインドの現在間隔（秒）。跳ねるたび半分になり、下限3秒
    private var remindIntervals: [String: Double] = [:]
    private var lastRemind: [String: Date] = [:]
    private var popStarts: [String: Date] = [:]
    private var hasBadgeBaseline = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)

        // Accessibility許可がなければシステムのプロンプトを出す
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)

        UserDefaults.standard.register(defaults: ["showCount": true, "pollInterval": 0.5,
                                                  "opacity": 0.8, "animateBounce": true, "popNewBadge": true,
                                                  "transitionMode": "fadeSlide", "hideNearPointer": true, "pinBorder": false,
                                                  "fadeEnabled": true])
        setupStatusItem()
        // ポインタ接近でピンを隠すための監視。他アプリ操作中も拾う。
        NSEvent.addGlobalMonitorForEvents(
            matching: [.mouseMoved, .leftMouseDragged, .rightMouseDragged,
                       .otherMouseDragged]) { [weak self] _ in
            self?.updatePointerLocation()
        }
        NSEvent.addLocalMonitorForEvents(
            matching: [.mouseMoved, .leftMouseDragged, .rightMouseDragged,
                       .otherMouseDragged]) { [weak self] event in
            self?.updatePointerLocation()
            return event
        }
        rebuildWindow()
        updatePointerLocation()
        refresh()
        startTimer()
        NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil, queue: .main) { [weak self] _ in
            self?.rebuildWindow()
            self?.refresh()
        }
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification,
            object: nil, queue: .main) { [weak self] _ in
            let reduce = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            self?.dotViews.forEach { $0.reduceMotion = reduce }
            self?.updateBreathingTimer()
        }
        // ライト／ダーク切り替えでプリセット色（system color）を描き直す
        DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name("AppleInterfaceThemeChangedNotification"),
            object: nil, queue: .main) { [weak self] _ in
            self?.dotViews.forEach { $0.needsDisplay = true }
        }
    }

    // メニューバー用のピン型テンプレートアイコン
    private static func menuBarIcon() -> NSImage {
        let size = NSSize(width: 16, height: 16)
        let image = NSImage(size: size, flipped: false) { _ in
            NSColor.black.setFill()
            let head = NSBezierPath(ovalIn: NSRect(x: 3.5, y: 6, width: 9, height: 9))
            head.fill()
            let tip = NSBezierPath()
            tip.move(to: NSPoint(x: 5.8, y: 7.5))
            tip.line(to: NSPoint(x: 10.2, y: 7.5))
            tip.line(to: NSPoint(x: 8, y: 1.5))
            tip.close()
            tip.fill()
            // 頭の穴は透明に抜く
            NSGraphicsContext.current?.compositingOperation = .clear
            NSBezierPath(ovalIn: NSRect(x: 6.4, y: 8.9, width: 3.2, height: 3.2)).fill()
            return true
        }
        image.isTemplate = true
        return image
    }

    private func setupStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        statusItem?.button?.image = Self.menuBarIcon()
        let menu = NSMenu()
        menu.delegate = self
        let info = NSMenuItem(title: "DockGlimpse", action: nil, keyEquivalent: "")
        info.isEnabled = false
        menu.addItem(info)
        menu.addItem(.separator())
        let countItem = NSMenuItem(title: L("menu.showCount"),
                                   action: #selector(toggleShowCount(_:)),
                                   keyEquivalent: "")
        countItem.target = self
        countItem.state = UserDefaults.standard.bool(forKey: "showCount") ? .on : .off
        menu.addItem(countItem)
        // アニメーション系はサブメニューにまとめる
        let animationItem = NSMenuItem(title: L("menu.animation"), action: nil,
                                       keyEquivalent: "")
        let animationMenu = NSMenu()
        let bounceItem = NSMenuItem(title: L("menu.bounce"),
                                    action: #selector(toggleAnimateBounce(_:)),
                                    keyEquivalent: "")
        bounceItem.target = self
        bounceItem.state = UserDefaults.standard.bool(forKey: "animateBounce") ? .on : .off
        animationMenu.addItem(bounceItem)
        let popItem = NSMenuItem(title: L("menu.pop"),
                                 action: #selector(togglePopNewBadge(_:)),
                                 keyEquivalent: "")
        popItem.target = self
        popItem.state = UserDefaults.standard.bool(forKey: "popNewBadge") ? .on : .off
        animationMenu.addItem(popItem)
        let remindItem = NSMenuItem(title: L("menu.remind"), action: nil, keyEquivalent: "")
        let remindMenu = NSMenu()
        for minutes in [0, 5, 15, 30, 60] {
            let item = NSMenuItem(
                title: minutes == 0 ? L("menu.remindOff")
                    : String(format: L("menu.remindMinutes"), minutes),
                action: #selector(setRemindInterval(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = minutes
            item.state = UserDefaults.standard.integer(forKey: "remindMinutes") == minutes ? .on : .off
            remindMenu.addItem(item)
        }
        remindItem.submenu = remindMenu
        animationMenu.addItem(remindItem)
        let breatheItem = NSMenuItem(title: L("menu.breathing"),
                                     action: #selector(toggleBreathing(_:)),
                                     keyEquivalent: "")
        breatheItem.target = self
        breatheItem.state = UserDefaults.standard.bool(forKey: "breathing") ? .on : .off
        animationMenu.addItem(breatheItem)
        let hoverItem = NSMenuItem(title: L("menu.hideNearPointer"),
                                   action: #selector(toggleHideNearPointer(_:)),
                                   keyEquivalent: "")
        hoverItem.target = self
        hoverItem.state = UserDefaults.standard.bool(forKey: "hideNearPointer") ? .on : .off
        menu.addItem(hoverItem)
        let transitionItem = NSMenuItem(title: L("menu.transition"), action: nil,
                                        keyEquivalent: "")
        let transitionMenu = NSMenu()
        for (title, mode) in [(L("transition.none"), DotView.TransitionMode.none),
                              (L("transition.fade"), .fade),
                              (L("transition.slide"), .slide),
                              (L("transition.fadeSlide"), .fadeSlide)] {
            let item = NSMenuItem(title: title,
                                  action: #selector(setTransitionMode(_:)),
                                  keyEquivalent: "")
            item.target = self
            item.representedObject = mode.rawValue
            item.state = currentTransitionMode() == mode ? .on : .off
            transitionMenu.addItem(item)
        }
        transitionItem.submenu = transitionMenu
        animationMenu.addItem(transitionItem)
        animationItem.submenu = animationMenu
        menu.addItem(animationItem)
        let intervalItem = NSMenuItem(title: L("menu.pollInterval"), action: nil, keyEquivalent: "")
        let intervalMenu = NSMenu()
        for value in [0.1, 0.2, 0.5, 1.0] {
            let item = NSMenuItem(title: String(format: L("menu.seconds"), value),
                                  action: #selector(setPollInterval(_:)),
                                  keyEquivalent: "")
            item.target = self
            item.representedObject = value
            item.state = abs(UserDefaults.standard.double(forKey: "pollInterval") - value) < 0.001 ? .on : .off
            intervalMenu.addItem(item)
        }
        intervalItem.submenu = intervalMenu
        menu.addItem(intervalItem)
        let opacityItem = NSMenuItem(title: L("menu.opacity"), action: nil, keyEquivalent: "")
        let opacityMenu = NSMenu()
        for value in [1.0, 0.8, 0.6, 0.4, 0.25] {
            let item = NSMenuItem(title: "\(Int(value * 100))%",
                                  action: #selector(setOpacity(_:)),
                                  keyEquivalent: "")
            item.target = self
            item.representedObject = value
            item.state = abs(UserDefaults.standard.double(forKey: "opacity") - value) < 0.001 ? .on : .off
            opacityMenu.addItem(item)
        }
        opacityItem.submenu = opacityMenu
        menu.addItem(opacityItem)
        let colorItem = NSMenuItem(title: L("menu.pinColor"), action: nil, keyEquivalent: "")
        let colorMenu = NSMenu()
        for preset in Self.colorPresets {
            let item = NSMenuItem(title: preset.name == "赤" ? L("color.redDefault") : L("color.\(preset.key)"),
                                  action: #selector(setPinColorPreset(_:)),
                                  keyEquivalent: "")
            item.target = self
            item.representedObject = preset.name
            colorMenu.addItem(item)
        }
        colorMenu.addItem(.separator())
        let appColorItem = NSMenuItem(title: L("color.app"),
                                      action: #selector(setAppColorMode(_:)),
                                      keyEquivalent: "")
        appColorItem.target = self
        appColorItem.representedObject = "アプリ"
        colorMenu.addItem(appColorItem)
        let customItem = NSMenuItem(title: L("menu.customColor"),
                                    action: #selector(openColorPanel(_:)),
                                    keyEquivalent: "")
        customItem.target = self
        customItem.representedObject = "カスタム"
        colorMenu.addItem(customItem)
        colorMenu.addItem(.separator())
        let borderItem = NSMenuItem(title: L("menu.pinBorder"),
                                    action: #selector(togglePinBorder(_:)),
                                    keyEquivalent: "")
        borderItem.target = self
        borderItem.state = UserDefaults.standard.bool(forKey: "pinBorder") ? .on : .off
        colorMenu.addItem(borderItem)
        let earsItem = NSMenuItem(title: L("menu.catEars"),
                                  action: #selector(toggleCatEars(_:)),
                                  keyEquivalent: "")
        earsItem.target = self
        earsItem.state = UserDefaults.standard.bool(forKey: "catEars") ? .on : .off
        colorMenu.addItem(earsItem)
        colorItem.submenu = colorMenu
        self.colorMenu = colorMenu
        menu.addItem(colorItem)
        updateColorMenuChecks()
        let loginItem = NSMenuItem(title: L("menu.loginItem"),
                                   action: #selector(toggleLoginItem(_:)),
                                   keyEquivalent: "")
        loginItem.target = self
        loginItem.state = SMAppService.mainApp.status == .enabled ? .on : .off
        loginMenuItem = loginItem
        menu.addItem(loginItem)
        menu.addItem(NSMenuItem(title: L("menu.quit"), action: #selector(NSApplication.terminate(_:)),
                                keyEquivalent: "q"))
        statusItem?.menu = menu
    }

    func menuWillOpen(_ menu: NSMenu) {
        // システム設定側で承認・解除されていても追随する
        loginMenuItem?.state =
            SMAppService.mainApp.status == .enabled ? .on : .off
    }

    private func startTimer() {
        timer?.invalidate()
        let interval = max(0.05, UserDefaults.standard.double(forKey: "pollInterval"))
        let timer = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
            self?.refresh()
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    @objc private func setPollInterval(_ sender: NSMenuItem) {
        guard let value = sender.representedObject as? Double else { return }
        UserDefaults.standard.set(value, forKey: "pollInterval")
        sender.menu?.items.forEach { $0.state = ($0 == sender) ? .on : .off }
        startTimer()
    }

    @objc private func setOpacity(_ sender: NSMenuItem) {
        guard let value = sender.representedObject as? Double else { return }
        UserDefaults.standard.set(value, forKey: "opacity")
        sender.menu?.items.forEach { $0.state = ($0 == sender) ? .on : .off }
        dotViews.forEach { $0.opacity = CGFloat(value) }
    }

    @objc private func toggleShowCount(_ sender: NSMenuItem) {
        let newValue = !UserDefaults.standard.bool(forKey: "showCount")
        UserDefaults.standard.set(newValue, forKey: "showCount")
        sender.state = newValue ? .on : .off
        dotViews.forEach { $0.showCount = newValue }
    }

    @objc private func toggleAnimateBounce(_ sender: NSMenuItem) {
        let newValue = !UserDefaults.standard.bool(forKey: "animateBounce")
        UserDefaults.standard.set(newValue, forKey: "animateBounce")
        sender.state = newValue ? .on : .off
    }

    @objc private func setRemindInterval(_ sender: NSMenuItem) {
        guard let minutes = sender.representedObject as? Int else { return }
        UserDefaults.standard.set(minutes, forKey: "remindMinutes")
        sender.menu?.items.forEach {
            $0.state = ($0.representedObject as? Int) == minutes ? .on : .off
        }
        // 設定した時点から数え直す
        lastBadgeChange = lastBadgeChange.mapValues { _ in Date() }
    }

    @objc private func togglePopNewBadge(_ sender: NSMenuItem) {
        let newValue = !UserDefaults.standard.bool(forKey: "popNewBadge")
        UserDefaults.standard.set(newValue, forKey: "popNewBadge")
        sender.state = newValue ? .on : .off
    }

    @objc private func toggleHideNearPointer(_ sender: NSMenuItem) {
        let newValue = !UserDefaults.standard.bool(forKey: "hideNearPointer")
        UserDefaults.standard.set(newValue, forKey: "hideNearPointer")
        sender.state = newValue ? .on : .off
        dotViews.forEach { $0.hideNearPointer = newValue }
        if newValue { updatePointerLocation() }
        if dotViews.contains(where: { $0.isTransitioning }) { startAnimationTimer() }
    }

    // ポインタ位置を各画面のビュー座標へ変換して渡す
    private func updatePointerLocation() {
        let location = NSEvent.mouseLocation
        for (window, view) in zip(windows, dotViews) {
            view.pointerLocation = view.convert(
                window.convertPoint(fromScreen: location), from: nil)
        }
        if dotViews.contains(where: { $0.isTransitioning }) { startAnimationTimer() }
    }

    // 旧設定（fadeEnabled）しかない場合はそれを引き継ぐ
    private func currentTransitionMode() -> DotView.TransitionMode {
        if let raw = UserDefaults.standard.string(forKey: "transitionMode"),
           let mode = DotView.TransitionMode(rawValue: raw) {
            return mode
        }
        return UserDefaults.standard.bool(forKey: "fadeEnabled") ? .fade : .none
    }

    @objc private func setTransitionMode(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let mode = DotView.TransitionMode(rawValue: raw) else { return }
        UserDefaults.standard.set(raw, forKey: "transitionMode")
        sender.menu?.items.forEach {
            $0.state = ($0.representedObject as? String) == raw ? .on : .off
        }
        dotViews.forEach { $0.transitionMode = mode }
    }

    // プリセットは名前で保存し、system colorのまま使うので
    // ライト／ダークモードに追随する。カスタム色は成分で保存する固定色。
    // 何も保存されていなければデフォルトの赤（systemRed）。
    private func currentPinColor() -> NSColor {
        if let name = UserDefaults.standard.string(forKey: "pinColorPreset"),
           let preset = Self.colorPresets.first(where: { $0.name == name }) {
            return preset.color
        }
        if let components = UserDefaults.standard.array(forKey: "pinColor") as? [Double],
           components.count == 3 {
            return NSColor(srgbRed: components[0], green: components[1],
                           blue: components[2], alpha: 1)
        }
        return .systemRed
    }

    private func applyCustomPinColor(_ color: NSColor) {
        let rgb = color.usingColorSpace(.sRGB) ?? color
        UserDefaults.standard.set(false, forKey: "useAppColor")
        dotViews.forEach { $0.useAppColor = false }
        UserDefaults.standard.removeObject(forKey: "pinColorPreset")
        UserDefaults.standard.set([Double(rgb.redComponent), Double(rgb.greenComponent),
                                   Double(rgb.blueComponent)], forKey: "pinColor")
        dotViews.forEach { $0.pinColor = rgb }
        updateColorMenuChecks()
    }

    private func updateColorMenuChecks() {
        guard let colorMenu = colorMenu else { return }
        let presetName = UserDefaults.standard.string(forKey: "pinColorPreset")
        let hasCustom = UserDefaults.standard.array(forKey: "pinColor") != nil
        let appColor = UserDefaults.standard.bool(forKey: "useAppColor")
        for item in colorMenu.items {
            guard let name = item.representedObject as? String else { continue }
            if name == "アプリ" {
                item.state = appColor ? .on : .off
            } else if appColor {
                item.state = .off
            } else if name == "カスタム" {
                item.state = hasCustom ? .on : .off
            } else if name == "赤" {
                item.state = (presetName == nil && !hasCustom) || presetName == "赤" ? .on : .off
            } else {
                item.state = presetName == name ? .on : .off
            }
        }
    }

    @objc private func setPinColorPreset(_ sender: NSMenuItem) {
        guard let name = sender.representedObject as? String,
              let preset = Self.colorPresets.first(where: { $0.name == name }) else { return }
        UserDefaults.standard.removeObject(forKey: "pinColor")
        if name == "赤" {
            UserDefaults.standard.removeObject(forKey: "pinColorPreset")
        } else {
            UserDefaults.standard.set(name, forKey: "pinColorPreset")
        }
        UserDefaults.standard.set(false, forKey: "useAppColor")
        dotViews.forEach { $0.useAppColor = false; $0.pinColor = preset.color }
        updateColorMenuChecks()
    }

    @objc private func togglePinBorder(_ sender: NSMenuItem) {
        let newValue = !UserDefaults.standard.bool(forKey: "pinBorder")
        UserDefaults.standard.set(newValue, forKey: "pinBorder")
        sender.state = newValue ? .on : .off
        dotViews.forEach { $0.pinBorder = newValue }
    }

    @objc private func toggleBreathing(_ sender: NSMenuItem) {
        let newValue = !UserDefaults.standard.bool(forKey: "breathing")
        UserDefaults.standard.set(newValue, forKey: "breathing")
        sender.state = newValue ? .on : .off
        updateBreathingTimer()
    }

    // 明滅（呼吸）は再描画せず、ウィンドウのalphaだけを0.1秒ごとに
    // 段階的に変える。60fpsの常時描画にならず、合成も秒10回で済む。
    // 濃さは設定不透明度の50%〜100%を3秒周期で往復する。
    private func updateBreathingTimer() {
        let active = UserDefaults.standard.bool(forKey: "breathing")
            && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            && dotViews.contains { !$0.pins.isEmpty }
        if active {
            applyBreathingAlpha()
            guard breathingTimer == nil else { return }
            let timer = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in
                self?.applyBreathingAlpha()
            }
            timer.tolerance = 0.02
            RunLoop.main.add(timer, forMode: .common)
            breathingTimer = timer
        } else {
            breathingTimer?.invalidate()
            breathingTimer = nil
            windows.forEach { $0.alphaValue = 1 }
        }
    }

    private func applyBreathingAlpha() {
        let phase = Date().timeIntervalSince1970 * 2 * .pi / 3.0
        let factor = 0.75 + 0.25 * sin(phase)
        windows.forEach { $0.alphaValue = CGFloat(factor) }
    }

    @objc private func toggleCatEars(_ sender: NSMenuItem) {
        let newValue = !UserDefaults.standard.bool(forKey: "catEars")
        UserDefaults.standard.set(newValue, forKey: "catEars")
        sender.state = newValue ? .on : .off
        dotViews.forEach { $0.catEars = newValue }
    }

    @objc private func setAppColorMode(_ sender: NSMenuItem) {
        UserDefaults.standard.set(true, forKey: "useAppColor")
        dotViews.forEach { $0.useAppColor = true }
        updateColorMenuChecks()
        refresh()
    }

    // アプリのアイコンから代表色を取る。色相（＋無彩色）で集計し、
    // 一番強いグループの平均を使う。白・グレー主体なら白・グレーのピンになる。
    private var appColorCache: [String: PinRGB?] = [:]

    private func appColor(for tile: BadgedTile) -> PinRGB? {
        guard UserDefaults.standard.bool(forKey: "useAppColor"),
              let url = tile.appURL else { return nil }
        if let cached = appColorCache[url.path] { return cached }
        let color = Self.dominantColor(ofIconAt: url)
        appColorCache[url.path] = color
        if debugMode { print("app color \(tile.id): \(String(describing: color))") }
        return color
    }

    private static func dominantColor(ofIconAt url: URL) -> PinRGB? {
        let icon = NSWorkspace.shared.icon(forFile: url.path)
        let size = NSSize(width: 64, height: 64)
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 64, pixelsHigh: 64,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { return nil }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        icon.draw(in: NSRect(origin: .zero, size: size))
        NSGraphicsContext.restoreGraphicsState()
        // 色相24分割＋無彩色1つで集計する。有彩色は彩度を重みに、
        // 無彩色（白・グレー・黒）は弱めの重みで数える。
        // 白い図柄に引っ張られて代表色が白になるのを避けるため。
        var weight = [Double](repeating: 0, count: 25)
        var sumR = [Double](repeating: 0, count: 25)
        var sumG = [Double](repeating: 0, count: 25)
        var sumB = [Double](repeating: 0, count: 25)
        for y in 0..<64 {
            for x in 0..<64 {
                guard let c = rep.colorAt(x: x, y: y),
                      c.alphaComponent > 0.5 else { continue }
                var h: CGFloat = 0, sat: CGFloat = 0, bri: CGFloat = 0, a: CGFloat = 0
                c.getHue(&h, saturation: &sat, brightness: &bri, alpha: &a)
                let bin: Int
                let w: Double
                if sat > 0.25, bri > 0.15 {
                    bin = min(23, Int(h * 24))
                    w = Double(sat)
                } else {
                    bin = 24
                    w = 0.3
                }
                weight[bin] += w
                sumR[bin] += Double(c.redComponent) * w
                sumG[bin] += Double(c.greenComponent) * w
                sumB[bin] += Double(c.blueComponent) * w
            }
        }
        guard let best = weight.indices.max(by: { weight[$0] < weight[$1] }),
              weight[best] > 10 else { return nil }
        return PinRGB(r: CGFloat(sumR[best] / weight[best]),
                      g: CGFloat(sumG[best] / weight[best]),
                      b: CGFloat(sumB[best] / weight[best]))
    }

    @objc private func openColorPanel(_ sender: NSMenuItem) {
        let panel = NSColorPanel.shared
        panel.showsAlpha = false  // 不透明度は別設定
        panel.color = currentPinColor()
        panel.setTarget(self)
        panel.setAction(#selector(colorPanelChanged(_:)))
        NSApp.activate(ignoringOtherApps: true)
        panel.orderFront(nil)
    }

    @objc private func colorPanelChanged(_ sender: NSColorPanel) {
        applyCustomPinColor(sender.color)
    }

    @objc private func toggleLoginItem(_ sender: NSMenuItem) {
        do {
            let status = SMAppService.mainApp.status
            if status == .enabled {
                try SMAppService.mainApp.unregister()
                sender.state = .off
            } else if status == .requiresApproval {
                // 承認待ちで押されたら、解除ではなく設定画面を開く
                SMAppService.openSystemSettingsLoginItems()
            } else {
                try SMAppService.mainApp.register()
                if SMAppService.mainApp.status == .requiresApproval {
                    // macOS側の承認が要る場合は設定画面へ誘導する
                    sender.state = .off
                    SMAppService.openSystemSettingsLoginItems()
                } else {
                    sender.state = .on
                }
            }
        } catch {
            NSLog("DockGlimpse login item toggle failed: \(error)")
        }
    }

    private func rebuildWindow() {
        // 画面ごとに1枚ずつ。複数画面をまたぐ巨大ウィンドウは
        // macOSに片方の画面へ寄せられて描画位置がずれるため。
        windows.forEach { $0.orderOut(nil) }
        windows = []
        dotViews = []
        for screen in NSScreen.screens {
            let frame = screen.frame
            let window = NSWindow(contentRect: frame, styleMask: .borderless,
                                  backing: .buffered, defer: false)
            window.isOpaque = false
            window.backgroundColor = .clear
            window.hasShadow = false
            window.ignoresMouseEvents = true
            window.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.dockWindow)) + 1)
            window.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
            let view = DotView(frame: NSRect(origin: .zero, size: frame.size))
            view.showCount = UserDefaults.standard.bool(forKey: "showCount")
            view.opacity = CGFloat(min(1, max(0.1, UserDefaults.standard.double(forKey: "opacity"))))
            view.transitionMode = currentTransitionMode()
            view.reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            view.pinColor = currentPinColor()
            view.useAppColor = UserDefaults.standard.bool(forKey: "useAppColor")
            view.pinBorder = UserDefaults.standard.bool(forKey: "pinBorder")
            view.catEars = UserDefaults.standard.bool(forKey: "catEars")
            view.hideNearPointer = UserDefaults.standard.bool(forKey: "hideNearPointer")
            window.contentView = view
            window.orderFrontRegardless()
            windows.append(window)
            dotViews.append(view)
        }
        updateBreathingTimer()
    }

    // 跳ね・トランジションの間だけ60fpsで再描画する。終わったら止める。
    private func startAnimationTimer() {
        guard animationTimer == nil else { return }
        let timer = Timer(timeInterval: 1.0 / 60, repeats: true) { [weak self] _ in
            guard let strongSelf = self else { return }
            let now = Date()
            let bouncing = strongSelf.bounceStarts.values.contains {
                now.timeIntervalSince($0) < DotView.bounceDuration
            }
            let popping = strongSelf.popStarts.values.contains {
                now.timeIntervalSince($0) < DotView.popDuration
            }
            if !bouncing { strongSelf.bounceStarts = [:] }
            if !popping { strongSelf.popStarts = [:] }
            strongSelf.dotViews.forEach { $0.advanceTransitions(dt: 1.0 / 60) }
            if !bouncing, !popping,
               !strongSelf.dotViews.contains(where: { $0.isTransitioning }) {
                strongSelf.animationTimer?.invalidate()
                strongSelf.animationTimer = nil
            }
            strongSelf.dotViews.forEach { $0.needsDisplay = true }
        }
        RunLoop.main.add(timer, forMode: .common)
        animationTimer = timer
    }


    // Dockプロセスと各タイルに変化通知を登録する。タイル一覧が
    // 更新されたら登録し直す。Dockが再起動したらObserverを作り直す。
    private func setupDockObserverIfNeeded() {
        guard AXIsProcessTrusted(),
              let dock = NSRunningApplication.runningApplications(
                withBundleIdentifier: "com.apple.dock").first else { return }
        if axObserver == nil || observedDockPID != dock.processIdentifier {
            if let old = axObserver {
                CFRunLoopRemoveSource(CFRunLoopGetMain(),
                                      AXObserverGetRunLoopSource(old), .defaultMode)
            }
            var observer: AXObserver?
            guard AXObserverCreate(dock.processIdentifier, dockAXCallback,
                                   &observer) == .success, let observer else { return }
            axObserver = observer
            observedDockPID = dock.processIdentifier
            observedCacheStamp = .distantPast
            CFRunLoopAddSource(CFRunLoopGetMain(),
                               AXObserverGetRunLoopSource(observer), .defaultMode)
        }
        guard observedCacheStamp != lastTileCacheRefresh, let observer = axObserver
        else { return }
        observedCacheStamp = lastTileCacheRefresh
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        // バッジ（AXStatusLabel）の変化通知は存在せず、タイルへの
        // 値・タイトル等の通知登録は未対応エラー（-25207）になる。
        // 実際に届くのはDock要素への生成・破棄・選択変化だけなので、
        // それだけを登録してタイル一覧の取り直しに使う。
        // バッジ自体の検知はポーリングが本線。
        let notifications = [kAXCreatedNotification,
                             kAXUIElementDestroyedNotification,
                             kAXSelectedChildrenChangedNotification]
        let dockElement = AXUIElementCreateApplication(dock.processIdentifier)
        for name in notifications {
            _ = AXObserverAddNotification(observer, dockElement,
                                          name as CFString, refcon)
        }
        if debugMode { print("AXObserver registered for \(cachedTileElements.count) tiles") }
    }

    func handleDockAXNotification(_ name: String) {
        if debugMode { print("AX notification: \(name)") }
        // タイルの増減や並び替えでは要素一覧を取り直す
        if name == kAXCreatedNotification as String
            || name == kAXUIElementDestroyedNotification as String
            || name == kAXLayoutChangedNotification as String {
            lastTileCacheRefresh = .distantPast
        }
        guard !eventRefreshScheduled else { return }
        eventRefreshScheduled = true
        DispatchQueue.main.async { [weak self] in
            self?.eventRefreshScheduled = false
            self?.refresh()
        }
    }

    private func refresh() {
        guard AXIsProcessTrusted() else {
            dotViews.forEach { $0.pins = [] }
            previousBadges = [:]
            bounceStarts = [:]
            popStarts = [:]
            hasBadgeBaseline = false
            if dotViews.contains(where: { $0.isTransitioning }) { startAnimationTimer() }
            updateBreathingTimer()
            return
        }
        let tiles = currentBadgedTiles()
        setupDockObserverIfNeeded()
        // バッジの内容が変わったタイル（新規に付いたものも含む）を跳ねさせる。
        // 起動直後の初回は基準作りだけにして、全ピンが跳ねないようにする。
        let now = Date()
        var currentBadges: [String: String] = [:]
        for tile in tiles { currentBadges[tile.id] = tile.badge }
        if hasBadgeBaseline {
            let bounceEnabled = UserDefaults.standard.bool(forKey: "animateBounce")
            let popEnabled = UserDefaults.standard.bool(forKey: "popNewBadge")
            for (id, badge) in currentBadges where previousBadges[id] != badge {
                lastBadgeChange[id] = now
                remindIntervals[id] = nil
                lastRemind[id] = nil
                if previousBadges[id] == nil, popEnabled {
                    // 新規バッジ（0→n）は跳ねではなくポップさせる
                    popStarts[id] = now
                } else if bounceEnabled {
                    bounceStarts[id] = now
                }
            }
        }
        // 初回や新規タイルは今を基準にする
        for id in currentBadges.keys where lastBadgeChange[id] == nil {
            lastBadgeChange[id] = now
        }
        lastBadgeChange = lastBadgeChange.filter { currentBadges[$0.key] != nil }
        remindIntervals = remindIntervals.filter { currentBadges[$0.key] != nil }
        lastRemind = lastRemind.filter { currentBadges[$0.key] != nil }
        // リマインド: 放置が長いほど間隔を詰める（半分ずつ、下限3秒）
        let remindMinutes = UserDefaults.standard.integer(forKey: "remindMinutes")
        if remindMinutes > 0 {
            for (id, changed) in lastBadgeChange {
                let interval = remindIntervals[id] ?? Double(remindMinutes) * 60
                let since = lastRemind[id] ?? changed
                if now.timeIntervalSince(since) >= interval {
                    bounceStarts[id] = now
                    lastRemind[id] = now
                    remindIntervals[id] = max(3, interval / 2)
                }
            }
        }
        previousBadges = currentBadges
        hasBadgeBaseline = true
        bounceStarts = bounceStarts.filter {
            now.timeIntervalSince($0.value) < DotView.bounceDuration
        }
        popStarts = popStarts.filter {
            now.timeIntervalSince($0.value) < DotView.popDuration
        }
        for (index, screen) in NSScreen.screens.enumerated() where index < dotViews.count {
            let f = screen.frame
            dotViews[index].pins = tiles.compactMap { tile in
                // Dockが隠れているとき、タイルの画面中央側の辺が
                // 画面の辺と一致する。出ている間は一致しないので消える。
                // x/y範囲が重なる別画面にも出さない判定を兼ねる。
                if abs(tile.frame.maxY - f.minY) <= 2,
                   tile.frame.midX >= f.minX, tile.frame.midX <= f.maxX {
                    return DotView.Pin(id: tile.id, point: NSPoint(x: tile.frame.midX - f.minX, y: 0),
                                       edge: .bottom, badge: tile.badge, appColor: appColor(for: tile),
                                       bounceStart: bounceStarts[tile.id], popStart: popStarts[tile.id])
                }
                if abs(tile.frame.maxX - f.minX) <= 2,
                   tile.frame.midY >= f.minY, tile.frame.midY <= f.maxY {
                    return DotView.Pin(id: tile.id, point: NSPoint(x: 0, y: tile.frame.midY - f.minY),
                                       edge: .left, badge: tile.badge, appColor: appColor(for: tile),
                                       bounceStart: bounceStarts[tile.id], popStart: popStarts[tile.id])
                }
                if abs(tile.frame.minX - f.maxX) <= 2,
                   tile.frame.midY >= f.minY, tile.frame.midY <= f.maxY {
                    return DotView.Pin(id: tile.id, point: NSPoint(x: f.width, y: tile.frame.midY - f.minY),
                                       edge: .right, badge: tile.badge, appColor: appColor(for: tile),
                                       bounceStart: bounceStarts[tile.id], popStart: popStarts[tile.id])
                }
                return nil
            }
        }
        if !bounceStarts.isEmpty || !popStarts.isEmpty
            || dotViews.contains(where: { $0.isTransitioning }) {
            startAnimationTimer()
        }
        updateBreathingTimer()
    }
}

if CommandLine.arguments.contains("--debug") {
    print("trusted=\(AXIsProcessTrusted())")
    print("screens=\(NSScreen.screens.map { $0.frame })")
    let tiles = currentBadgedTiles()
    print("badged tiles: \(tiles)")
    exit(0)
}

// uninstall.shから呼ばれる後片付け。ログイン項目の登録を外して終了する。
if CommandLine.arguments.contains("--unregister-login") {
    try? SMAppService.mainApp.unregister()
    exit(0)
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.run()
