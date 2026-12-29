import AppKit
import SwiftUI

/// Ephemeral local chat. The full draft survives focus changes and is never
/// shortened before dispatch, including its final safety instructions.
enum ChatDraft {
    static let limit=500
    static func accepted(_ input:String)->String? {
        let text=input.trimmingCharacters(in:.whitespacesAndNewlines)
        return (1...limit).contains(text.count) ? text : nil
    }
    // A Return queued before a restored draft became visible, or a held key,
    // must never be interpreted as permission to send that draft.
    static func canSubmitReturn(visible:Bool,focused:Bool,repeated:Bool,keyTime:TimeInterval,readyTime:TimeInterval)->Bool {
        visible && focused && !repeated && keyTime.isFinite && keyTime >= readyTime
    }
    static func height(_ content:CGFloat)->CGFloat {
        min(86,max(25,ceil(content)+4))
    }
}

final class ChatPanel: NSObject,NSTextViewDelegate {
    final class Window:NSPanel {
        override var canBecomeKey:Bool {true}
        override var canBecomeMain:Bool {false}

        // Accessory apps may have no Edit menu to forward these shortcuts.
        override func performKeyEquivalent(with event:NSEvent)->Bool {
            guard isKeyWindow,let text=firstResponder as? NSTextView,
                  let key=event.charactersIgnoringModifiers?.lowercased() else {
                return super.performKeyEquivalent(with:event)
            }
            let flags=event.modifierFlags.intersection([.command,.option,.control,.shift])
            if flags == .command {
                switch key {
                case "a": text.selectAll(nil)
                case "c": text.copy(nil)
                case "x" where text.isEditable: text.cut(nil)
                case "v" where text.isEditable: text.pasteAsPlainText(nil)
                case "z" where text.isEditable: text.undoManager?.undo()
                default:return super.performKeyEquivalent(with:event)
                }
                return true
            }
            if flags == [.command,.shift],text.isEditable,key=="z" {text.undoManager?.redo();return true}
            return super.performKeyEquivalent(with:event)
        }
    }
    enum Detail {case goal,care,inspection,stomach,review(EvidenceFilter),observation(CareQuestion)}
    private let header=NSTextField(labelWithString:"鲸鱼娘")
    private let face=NSImageView()
    private let pin=NSButton()
    private let dismiss=NSButton()
    private let editor=NSView()
    private let quickRow=NSView()
    private var pinned=false
    var portrait:NSImage? {didSet{face.image=portrait}}
    private var hasReply:Bool {
        guard let last else {return false}
        return (0..<600).contains(Date().timeIntervalSince(last.date))
    }
    let panel:Window
    private let field=NSTextView()
    private let scroll=NSScrollView()
    private let answer=NSTextView()
    private let history=NSScrollView()
    private final class Surface:NSView {
        var onAppearance:(()->Void)?
        override func viewDidChangeEffectiveAppearance() {
            super.viewDidChangeEffectiveAppearance()
            needsDisplay=true
            onAppearance?()
        }
        override func draw(_ dirtyRect:NSRect) {
            let dark=effectiveAppearance.bestMatch(from:[.darkAqua,.aqua]) == .darkAqua
            let top = dark ? NSColor(srgbRed:0.095,green:0.20,blue:0.25,alpha:1)
                           : NSColor(srgbRed:0.88,green:0.966,blue:0.97,alpha:1)
            let bottom = dark ? NSColor(srgbRed:0.070,green:0.124,blue:0.177,alpha:1)
                              : NSColor(srgbRed:0.964,green:0.979,blue:0.994,alpha:1)
            NSGradient(starting:bottom,ending:top)?.draw(in:bounds,angle:105)
        }
    }
    private let box=Surface()
    private let placeholder=NSTextField(labelWithString:"回车发送，⇧ 回车换行")
    private let warning=NSTextField(labelWithString:"")
    private let submit=NSButton()
    private let recent=NSButton()
    private let detailButton=NSButton()
    private var anchor=NSRect.zero
    private var bounds=NSRect.zero
    private var last: (line:String, date:Date, detail:Detail?)?
    private var expiry:DispatchWorkItem?
    private var expanded=false
    private var waiting=false
    private var reflowing=false
    private var hintTimer:DispatchWorkItem?
    func expireHints(at date:Date, reset:@escaping ()->[String]) {
        hintTimer?.cancel()
        let item=DispatchWorkItem { [weak self] in
            guard let self, self.isOpen else {return}
            self.prompts=reset()
            self.layout()
        }
        hintTimer=item
        DispatchQueue.main.asyncAfter(deadline:.now()+max(0,date.timeIntervalSinceNow)+0.1,execute:item)
    }
    var onSend:((String)->Void)?
    var onClose:(()->Void)?
    var onTyping:(()->Void)?
    var onDetail:((Detail)->Void)?
    static let examples=["空间变化","谁占了内存","任务收尾"]
    var onBrain:(()->Void)?
    var connected=false {didSet{
        header.stringValue=connected ? "鲸鱼娘 · DeepSeek":"鲸鱼娘 · 本机"
        layout()
    }}
    var prompts=ChatPanel.examples { didSet {
        hintTimer?.cancel()
        hintTimer=nil
    }}
    private var readyForReturn=TimeInterval.infinity
    private var resignObserver:NSObjectProtocol?
    private var keyObserver:NSObjectProtocol?
    private var closeOnResign:DispatchWorkItem?
    private(set) var isOpen=false

    override init() {
        panel=Window(contentRect:NSRect(x:0,y:0,width:380,height:86),styleMask:[.borderless,.nonactivatingPanel],backing:.buffered,defer:false)
        super.init()
        panel.isOpaque=false
        panel.backgroundColor = .clear
        panel.hasShadow=true
        panel.level = .floating
        panel.collectionBehavior=[.canJoinAllSpaces,.fullScreenAuxiliary,.ignoresCycle]
        panel.hidesOnDeactivate=false
        panel.isReleasedWhenClosed=false
        box.wantsLayer=true
        box.onAppearance={ [weak self] in self?.layout() }
        box.layerContentsRedrawPolicy = .duringViewResize
        box.layer?.cornerRadius=19
        box.layer?.cornerCurve = .continuous
        box.layer?.masksToBounds=true
        box.layer?.borderWidth=0.75
        panel.contentView=box
        editor.wantsLayer=true
        editor.layer?.cornerRadius=13
        editor.layer?.cornerCurve = .continuous
        editor.layer?.borderWidth=1
        box.addSubview(editor)
        box.addSubview(header)
        header.font=NSFont.systemFont(ofSize:15,weight:.semibold)
        face.imageScaling = .scaleProportionallyUpOrDown
        face.setAccessibilityElement(false)
        box.addSubview(face)
        box.addSubview(quickRow)
        for (button,symbol,title,action) in [(recent,"clock.arrow.circlepath","上次回答",#selector(toggleAnswer)),
                                          (pin,"pin","保持对话窗口",#selector(togglePin)),
                                          (dismiss,"xmark","收起对话",#selector(hideChat))] {
            button.isBordered=false
            button.title=""
            button.image=NSImage(systemSymbolName:symbol,accessibilityDescription:title)
            button.symbolConfiguration=NSImage.SymbolConfiguration(pointSize:13,weight:.semibold)
            button.setAccessibilityLabel(title)
            button.toolTip=title
            button.target=self
            button.action=action
            box.addSubview(button)
        }
        detailButton.target=self
        detailButton.action=#selector(details)
        detailButton.title="看详情"
        for (view,document) in [(scroll,field),(history,answer)] {
            view.drawsBackground=false
            view.hasVerticalScroller=true
            view.autohidesScrollers=true
            view.scrollerStyle = .overlay
            document.isRichText=false
            document.isAutomaticLinkDetectionEnabled=false
            document.isAutomaticQuoteSubstitutionEnabled=false
            document.isAutomaticDashSubstitutionEnabled=false
            document.allowsUndo=true
            document.isHorizontallyResizable=false
            document.isVerticallyResizable=true
            document.minSize=NSSize(width:0,height:20)
            document.maxSize=NSSize(width:10000,height:CGFloat.greatestFiniteMagnitude)
            document.textContainer?.widthTracksTextView=true
            document.textContainer?.containerSize=NSSize(width:340,height:CGFloat.greatestFiniteMagnitude)
            document.textContainerInset=NSSize(width:0,height:2)
            document.drawsBackground=false
            document.font=NSFont.systemFont(ofSize:14)
            document.textColor = .labelColor
            view.documentView=document
            box.addSubview(view)
        }
        answer.isEditable=false
        answer.isSelectable=true
        let paragraph=NSMutableParagraphStyle()
        paragraph.lineSpacing=3
        answer.defaultParagraphStyle=paragraph
        answer.setAccessibilityLabel("上次回答")
        field.delegate=self
        field.setAccessibilityLabel("跟鲸鱼娘聊天")
        field.setAccessibilityHelp("回车发送，按 Shift 和回车换行，按 Esc 取消。")
        placeholder.textColor = .secondaryLabelColor
        placeholder.font=NSFont.systemFont(ofSize:13)
        warning.textColor = .systemOrange
        warning.font=NSFont.systemFont(ofSize:12)
        box.addSubview(placeholder,positioned:.below,relativeTo:scroll)
        box.addSubview(warning)
        submit.image=NSImage(systemSymbolName:"arrow.up.circle.fill",accessibilityDescription:"发送")
        submit.title=""
        submit.toolTip="回车发送 · ⇧ 回车换行"
        submit.symbolConfiguration=NSImage.SymbolConfiguration(pointSize:26,weight:.medium)
        submit.isBordered=false
        submit.contentTintColor = .controlAccentColor
        submit.target=self
        submit.action=#selector(send)
        submit.setAccessibilityLabel("发送")
        box.addSubview(submit)
    }

    func remember(_ line:String,detail:Detail?=nil) {
        guard !line.isEmpty else {return}
        last=(Persona.wording(line),Date(),detail)
        expiry?.cancel()
        let item=DispatchWorkItem { [weak self] in
            guard let self,!self.hasReply else {return}
            self.last=nil
            self.answer.string=""
            self.expanded=false
            self.layout()
        }
        expiry=item
        DispatchQueue.main.asyncAfter(deadline:.now()+600.1,execute:item)
        expanded = !field.hasMarkedText()
        layout()
    }

    // A background result can update the scan's own reply, never an unrelated
    // conversation which has happened since then.
    func inspectionFinished(_ line:String,detail:Detail?=nil) {
        guard let current=last?.detail else {return}
        switch current {
        case .goal,.care,.inspection:break
        default:return
        }
        if case .goal = detail {prompts=["还差多少","查看扫描结果"]}
        else {prompts = detail == nil ? Self.examples : ["深入判断剩余暂存","旧更新包观察进度"]}
        remember(line,detail:detail)
    }

    private func configureShortcuts(width:CGFloat,ink:NSColor,dark:Bool) {
        for child in quickRow.subviews {child.removeFromSuperview()}
        var x:CGFloat=0
        func place(_ btn:NSButton,primary:Bool) {
            let font=NSFont.systemFont(ofSize:12.5,weight:.medium)
            let label=btn.title
            let w=ceil((label as NSString).size(withAttributes:[.font:font]).width)+22
            guard x+w<=width else {return}
            btn.isBordered=false
            btn.wantsLayer=true
            btn.layer?.cornerRadius=12
            btn.layer?.backgroundColor=(primary ? ink.withAlphaComponent(dark ? 0.17 : 0.12) :
                NSColor.white.withAlphaComponent(dark ? 0.092 : 0.82)).cgColor
            btn.layer?.borderWidth=0.75
            btn.layer?.borderColor=ink.withAlphaComponent(primary ? 0.22 : 0.13).cgColor
            btn.attributedTitle=NSAttributedString(string:label,attributes:[.font:font,.foregroundColor:primary ? ink : (dark ? NSColor.white : NSColor(srgbRed:0.15,green:0.26,blue:0.32,alpha:1))])
            btn.setAccessibilityLabel(label)
            btn.frame=NSRect(x:x,y:0,width:w,height:25)
            quickRow.addSubview(btn)
            x+=w+6
        }
        if expanded,last?.detail != nil {place(detailButton,primary:true)}
        if !waiting,!field.hasMarkedText(),field.string.isEmpty {
            if !connected,prompts==Self.examples,onBrain != nil {
                place(NSButton(title:"连接 DeepSeek",target:self,action:#selector(connect)),primary:true)
            }
            for hint in prompts.prefix(4) {
                let btn=NSButton(title:hint,target:self,action:#selector(suggest(_:)))
                btn.toolTip=isPlayHint(hint) ? "点一下和她玩" : "填入问题，回车发送"
                place(btn,primary:hint == "来猜拳")
            }
        }
        quickRow.isHidden=quickRow.subviews.isEmpty
    }

    private func isPlayHint(_ text:String)->Bool {
        ["来猜拳","石头","剪刀","布","不玩了","再来一把","抱抱","击掌","再来一次"].contains(text)
    }
    @objc private func togglePin(){
        pinned.toggle()
        layout()
        panel.makeFirstResponder(field)
    }
    @objc private func hideChat(){close(keepDraft:true)}
    func displays(_ line:String)->Bool {
        isOpen && expanded && !history.isHidden && last?.line == line
    }
    func yieldToWindow() {
        if !pinned {close(keepDraft:true)}
    }

    private func layout() {
        guard isOpen,!reflowing else {return}
        reflowing=true
        defer {reflowing=false}
        let w=min(CGFloat(412),bounds.width-8)
        let width=w-84
        if !hasReply {last=nil;expanded=false;answer.string=""}
        box.effectiveAppearance.performAsCurrentDrawingAppearance {
            let dark=box.effectiveAppearance.bestMatch(from:[.darkAqua,.aqua]) == .darkAqua
            let ink=dark ? NSColor(srgbRed:0.41,green:0.88,blue:0.88,alpha:1) : NSColor(srgbRed:0.02,green:0.39,blue:0.44,alpha:1)
            box.needsDisplay = true
            let hint = dark ? NSColor(srgbRed:0.69,green:0.77,blue:0.81,alpha:1)
                            : NSColor(srgbRed:0.32,green:0.404,blue:0.45,alpha:1)
            placeholder.textColor=hint
            header.textColor = dark ? .white : NSColor(srgbRed:0.061,green:0.19,blue:0.255,alpha:1)
            answer.textColor = dark ? NSColor(white:0.96,alpha:1) : NSColor(srgbRed:0.102,green:0.17,blue:0.23,alpha:1)
            box.layer?.borderColor=ink.withAlphaComponent(0.22).cgColor
            editor.layer?.backgroundColor=NSColor.white.withAlphaComponent(dark ? 0.075 : 0.92).cgColor
            editor.layer?.borderColor=ink.withAlphaComponent(panel.isKeyWindow ? 0.36 : 0.16).cgColor
            pin.contentTintColor=pinned ? ink : hint
            let name=pinned ? "取消保持对话窗口" : "保持对话窗口"
            pin.toolTip=name
            pin.setAccessibilityLabel(name)
            pin.image=NSImage(systemSymbolName:pinned ? "pin.fill":"pin",accessibilityDescription:name)
            recent.isHidden=last==nil
            recent.contentTintColor=expanded ? ink : hint
            recent.toolTip=expanded ? "收起回答" : "上次回答"
            recent.setAccessibilityLabel(recent.toolTip)
            dismiss.contentTintColor = hint
            submit.contentTintColor=ink
            configureShortcuts(width:w-32,ink:ink,dark:dark)
        }
        func measured(_ text:NSTextView,_ width:CGFloat)->CGFloat {
            guard let container=text.textContainer,let manager=text.layoutManager else {return 25}
            text.setFrameSize(NSSize(width:width,height:max(text.frame.height,24)))
            container.containerSize=NSSize(width:width,height:CGFloat.greatestFiniteMagnitude)
            manager.ensureLayout(for:container)
            let used=max(manager.usedRect(for:container).maxY,manager.extraLineFragmentUsedRect.maxY)
            return ceil(used)+5
        }
        let content=measured(field,width)
        let height=ChatDraft.height(content)
        let count=field.string.trimmingCharacters(in:.whitespacesAndNewlines).count
        let over=count>ChatDraft.limit
        if over {quickRow.isHidden=true}
        let bottom:CGFloat=over ? 48 : 24
        let rowY=bottom+height+20
        let top=quickRow.isHidden ? rowY : rowY+35
        history.isHidden = !expanded
        var h=top+44
        if expanded,let last {
            let update=answer.string != last.line
            if update {answer.string=last.line}
            let natural=measured(answer,w-36)
            let a=min(167,max(27,natural))
            history.frame=NSRect(x:18,y:top,width:w-36,height:a)
            answer.setFrameSize(NSSize(width:w-36,height:max(a,natural)))
            if update {answer.scrollRangeToVisible(NSRange(location:0,length:0))}
            h += a+8
        }
        let proposed=anchor.minX-w-10
        let x=proposed>=bounds.minX+4 ? proposed : anchor.maxX+10
        let y=anchor.midY-76
        panel.setFrame(NSRect(x:min(max(bounds.minX+4,x),bounds.maxX-w-4),
                              y:min(max(bounds.minY+4,y),bounds.maxY-h-4),width:w,height:h),display:true)
        face.frame=NSRect(x:11,y:h-44,width:38,height:38)
        header.frame=NSRect(x:face.image == nil ? 19 : 53,y:h-35,width:183,height:21)
        for (i,btn) in [dismiss,pin,recent].enumerated() {
            btn.frame=NSRect(x:w-42-CGFloat(i)*31,y:h-39,width:28,height:28)
        }
        quickRow.frame=NSRect(x:16,y:rowY,width:w-32,height:25)
        editor.frame=NSRect(x:13,y:bottom-10,width:w-26,height:height+20)
        scroll.frame=NSRect(x:21,y:bottom,width:width,height:height)
        field.setFrameSize(NSSize(width:width,height:max(height,content)))
        placeholder.frame=NSRect(x:24,y:bottom+height-23,width:width-4,height:20)
        placeholder.stringValue=waiting ? "让我想想……" : "告诉我你想做什么…"
        placeholder.isHidden = !field.string.isEmpty
        submit.frame=NSRect(x:w-53,y:bottom-3,width:32,height:32)
        submit.isEnabled = !waiting && !over && count>0
        warning.frame=NSRect(x:16,y:10,width:w-28,height:20)
        warning.isHidden = !over
        warning.stringValue=over ? "超出 \(count-ChatDraft.limit) 字，缩短后再发送。草稿已保留。" : ""
        if field.selectedRange().location != NSNotFound {field.scrollRangeToVisible(field.selectedRange())}
    }

    #if CLOSEOUT_TESTS
    func prepareOffscreen(){
        bounds=NSRect(x:-30000,y:-30000,width:1000,height:800)
        anchor=NSRect(x:-29400,y:-29600,width:80,height:80)
        isOpen=true
        layout()
        panel.orderBack(nil)
    }
    #endif
    func refocus(){
        NSApp.activate(ignoringOtherApps:true)
        panel.makeKeyAndOrderFront(nil)
        panel.makeFirstResponder(field)
    }
    func show(beside pet:NSRect,screen:NSScreen?) {
        guard let frame=(screen ?? NSScreen.main)?.visibleFrame else {return}
        anchor=pet
        bounds=frame
        isOpen=true
        expanded=false
        if let remembered=last, !(0..<600).contains(Date().timeIntervalSince(remembered.date)) {last=nil;answer.string=""}
        layout()
        NSApp.activate(ignoringOtherApps:true)
        readyForReturn = .infinity
        panel.makeKeyAndOrderFront(nil)
        panel.makeFirstResponder(field)
        readyForReturn = ProcessInfo.processInfo.systemUptime
        field.setSelectedRange(NSRange(location:(field.string as NSString).length,length:0))
        if let o=resignObserver {NotificationCenter.default.removeObserver(o)}
        resignObserver=NotificationCenter.default.addObserver(forName:NSWindow.didResignKeyNotification,object:panel,queue:.main) { [weak self] _ in
            guard let self else {return}
            self.readyForReturn = .infinity
            self.closeOnResign?.cancel()
            let item=DispatchWorkItem{ [weak self] in
                guard let self,!self.pinned,!self.panel.isKeyWindow else {return}
                self.close(keepDraft:true)
            }
            self.closeOnResign=item
            let grace:Double = self.field.string.isEmpty && !self.expanded && !self.waiting ? 10 : 30
            DispatchQueue.main.asyncAfter(deadline:.now()+grace,execute:item)
        }
        if let o=keyObserver {NotificationCenter.default.removeObserver(o)}
        keyObserver=NotificationCenter.default.addObserver(forName:NSWindow.didBecomeKeyNotification,object:panel,queue:.main) { [weak self] _ in
            self?.closeOnResign?.cancel()
            self?.readyForReturn=ProcessInfo.processInfo.systemUptime
            self?.layout()
        }
    }
    func close(keepDraft:Bool=false) {
        closeOnResign?.cancel()
        closeOnResign=nil
        readyForReturn = .infinity
        if !keepDraft {field.string="";field.undoManager?.removeAllActions()}
        guard isOpen else {return}
        isOpen=false
        if let o=resignObserver { NotificationCenter.default.removeObserver(o) }
        resignObserver=nil
        if let o=keyObserver {NotificationCenter.default.removeObserver(o)}
        keyObserver=nil
        pinned=false
        panel.orderOut(nil)
        onClose?()
    }
    func setWaiting(_ on:Bool){
        waiting=on
        field.isEditable = !on
        layout()
        if !on,isOpen {panel.makeFirstResponder(field)}
    }
    @objc private func connect(){onBrain?()}
    @objc private func suggest(_ button:NSButton){
        guard !waiting,!field.hasMarkedText(),field.string.isEmpty else{return}
        if isPlayHint(button.title) {
            panel.makeFirstResponder(field)
            onSend?(button.title)
            return
        }
        field.string=button.title
        field.setSelectedRange(NSRange(location:(field.string as NSString).length,length:0))
        panel.makeFirstResponder(field)
        layout()
    }
    @objc private func toggleAnswer(){
        expanded.toggle()
        layout()
        panel.makeFirstResponder(field)
    }
    @objc private func details(){
        guard hasReply,let route=last?.detail else {layout();return}
        close(keepDraft:true)
        onDetail?(route)
    }
    @objc private func send(){
        guard isOpen,panel.isVisible,!waiting,!field.hasMarkedText(),
              let text=ChatDraft.accepted(field.string) else {layout();return}
        field.string=""
        field.undoManager?.removeAllActions()
        expanded=false
        layout()
        onSend?(text)
    }
    func textDidChange(_ notification:Notification) {layout();onTyping?()}
    func textView(_ textView:NSTextView,doCommandBy selector:Selector)->Bool{
        if selector == #selector(NSResponder.cancelOperation(_:)) {close();return true}
        if selector == #selector(NSResponder.insertNewline(_:)) {
            if textView.hasMarkedText() {return false}
            guard let event=NSApp.currentEvent,event.type == .keyDown,
                  event.keyCode == 36 || event.keyCode == 76,
                  ChatDraft.canSubmitReturn(visible:isOpen && panel.isVisible,
                      focused:panel.isKeyWindow && panel.firstResponder === field && event.window === panel,
                      repeated:event.isARepeat,keyTime:event.timestamp,readyTime:readyForReturn) else {return true}
            if event.modifierFlags.contains(.shift) {textView.insertNewlineIgnoringFieldEditor(nil)}
            else {send()}
            return true
        }
        return false
    }
}

/// "可以吃这些吗？" — she asks before eating what the AI brain picked. Also
/// her calendar reminders (other buttons, and without taking the keyboard).
final class ConfirmPanel: NSObject {
    final class Window: NSPanel {
        override var canBecomeKey: Bool { true }
    }

    let panel: Window
    private let title = NSTextField(labelWithString: "")
    private let body = NSTextField(wrappingLabelWithString: "")
    private let yes = NSButton(title: "好呀，吃吧", target: nil, action: nil)
    private let no = NSButton(title: "先别吃", target: nil, action: nil)
    private var answer: ((Bool) -> Void)?
    private var timeout: DispatchWorkItem?
    /// The last answer came from a button (not from waiting too long or being put away).
    private(set) var tapped = false

    override init() {
        panel = Window(contentRect: NSRect(x: 0, y: 0, width: 280, height: 140),
                       styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        super.init()
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        let box = NSView()
        box.wantsLayer = true
        box.layer?.cornerRadius = 14
        box.layer?.backgroundColor = NSColor(calibratedRed: 1, green: 0.985, blue: 0.95, alpha: 0.98).cgColor
        box.layer?.borderColor = NSColor(calibratedRed: 0.95, green: 0.7, blue: 0.4, alpha: 0.9).cgColor
        box.layer?.borderWidth = 1.3
        panel.contentView = box
        title.font = NSFont.systemFont(ofSize: 13, weight: .bold)
        title.textColor = NSColor(calibratedRed: 0.35, green: 0.22, blue: 0.1, alpha: 1)
        body.font = NSFont.systemFont(ofSize: 12)
        body.textColor = NSColor(calibratedRed: 0.3, green: 0.25, blue: 0.2, alpha: 1)
        yes.bezelStyle = .rounded
        no.bezelStyle = .rounded
        yes.target = self
        yes.action = #selector(tapYes)
        no.target = self
        no.action = #selector(tapNo)
        for v in [title, body, yes, no] as [NSView] { box.addSubview(v) }
    }

    var isVisible: Bool { panel.isVisible }

    /// `no: nil` shows one button. `focus: false` leaves the keyboard where it is
    /// (a reminder must not take your typing).
    func ask(title t: String, message: String, beside pet: NSRect, screen: NSScreen?, seconds: TimeInterval = 115,
             yes yesTitle: String = "好呀，吃吧", no noTitle: String? = "先别吃", focus: Bool = true,
             answer: @escaping (Bool) -> Void) {
        let before = self.answer
        self.answer = nil
        tapped = false
        before?(false)
        self.answer = answer
        title.stringValue = t
        body.stringValue = message
        yes.title = yesTitle
        no.title = noTitle ?? ""
        no.isHidden = noTitle == nil
        no.keyEquivalent = noTitle == nil ? "":"\r"
        yes.keyEquivalent = noTitle == nil ? "\r":""
        let w: CGFloat = 280
        title.lineBreakMode = .byTruncatingTail
        let titleH: CGFloat = 18
        let bodySize = body.sizeThatFits(NSSize(width: w - 28, height: 400))
        let h = 14 + titleH + 6 + bodySize.height + 12 + 28 + 12
        title.frame = NSRect(x: 14, y: h - 14 - titleH, width: w - 28, height: titleH)
        body.frame = NSRect(x: 14, y: h - 14 - titleH - 6 - bodySize.height, width: w - 28, height: bodySize.height)
        let yw = max(100, yes.intrinsicContentSize.width + 16), nw = max(80, no.intrinsicContentSize.width + 16)
        yes.frame = NSRect(x: w - 14 - yw, y: 12, width: yw, height: 28)
        no.frame = NSRect(x: w - 14 - yw - 8 - nw, y: 12, width: nw, height: 28)
        var x = pet.minX - w - 6
        if let vf = screen?.visibleFrame, x < vf.minX + 4 { x = pet.maxX + 6 }
        var y = pet.maxY - h
        if let vf = screen?.visibleFrame { y = min(max(vf.minY + 4, y), vf.maxY - h) }
        panel.setFrame(NSRect(x: x, y: y, width: w, height: h), display: true)
        if focus {
            NSApp.activate(ignoringOtherApps: true)
            panel.makeKeyAndOrderFront(nil)
        } else {
            panel.orderFrontRegardless()
        }
        timeout?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.finish(false) }
        timeout = work
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: work)
    }

    func dismiss() { finish(false) }

    #if CLOSEOUT_TESTS
    /// Debug channel: answer as if a button was clicked.
    func respond(_ ok: Bool) { tapped = true; finish(ok) }
    #endif

    @objc private func tapYes() { tapped = true; finish(true) }
    @objc private func tapNo() { tapped = true; finish(false) }

    private func finish(_ ok: Bool) {
        timeout?.cancel()
        timeout = nil
        panel.orderOut(nil)
        let a = answer
        answer = nil
        a?(ok)
    }
}

// MARK: - brain settings window

final class BrainSettings: ObservableObject {
    @Published var status = ""
    @Published var keyHint = ""
    @Published var needsAccess = false
    @Published var savingKey = false
    @Published var hasFile = false
    @Published var savedLocally = false
    @Published var stored = false
    @Published var automatic = false
    @Published var connected = false
    @Published var connecting = false
    @Published var piPath = ""
    @Published var spent = ""
    @Published var budget: Double = BrainConfig.dailyBudget
    @Published var proactive = BrainConfig.proactive
    @Published var autonomy = BrainConfig.autonomy
    @Published var liveliness = BrainConfig.liveliness
    var onConnect: (() -> Void)?
    var onDisconnect:(() -> Void)?
    var onUseOnce:((String)->Void)?
    var onSave: ((String) -> Void)?
    var onRemove: (() -> Void)?
    var onTry: (() -> Void)?

    func refresh(brain: Brain) {
        switch brain.status {
        case .off: status = savedLocally && hasFile ? "已加密保存，可主动分析 · 聊天未连接":"仅本机 · 聊天未连接"
        case .missing: status = "没有本机加密密钥，请在下方配置。"
        case .locked: status = "无法打开加密文件，未重试。原文件保留。"
        case .keyTimeout: status = "连接超时，当前仅本机可用。不会自动重试。"
        case .starting: status = "正在连接，本机功能可照常使用。"
        case .ready: status = "已连接 DeepSeek Flash"
        case .busy: status = "DeepSeek 正在回复"
        case .failed(let e):
            status = BrainConfig.enabled && brain.storage != nil && BrainSession.live.ticket != nil ?
                "清理判断可单独使用已载入的密钥。在线闲聊暂不可用。"+e : e
        }
        stored=brain.storage == .encryptedFile
        automatic=BrainConfig.autoConnect
        connected=brain.status == .ready || brain.status == .busy
        connecting=brain.status == .starting
        needsAccess=brain.storage==nil && !connected && !connecting
        keyHint = brain.keyHint
        piPath = BrainConfig.findPi()?.path ?? ""
        spent = String(format: "今日预估 $%.4f（约 ¥%.2f）", BrainConfig.spentToday, BrainConfig.spentToday * 7.2)
    }
}

struct BrainSettingsView: View {
    @ObservedObject var s: BrainSettings
    @AppStorage(BrainConfig.manualKey) private var feePolicy=""
    private var uncapped:Bool{feePolicy==BrainConfig.explicitChoice}
    @State private var reviewImport=false
    @State private var key = ""

    @State private var entering=false
    @Environment(\.colorScheme) private var scheme
    private var ink:Color {scheme == .dark ? .mint:Color(red:0.02,green:0.36,blue:0.40)}
    private var token:String {key.trimmingCharacters(in:.whitespacesAndNewlines)}
    private var canSubmit:Bool {s.needsAccess && !s.savingKey && BrainConfig.acceptsInput(token)}
    private func leaveInput(){key="";entering=false}
    private func submit(save:Bool) {
        guard canSubmit else{return}
        let value=token
        leaveInput()
        if save{s.onSave?(value)}else{s.onUseOnce?(value)}
    }
    var body:some View {
        VStack(spacing:0){
            HStack(spacing:14){
                PetPortrait(pose:"think").frame(width:72,height:72)
                VStack(alignment:.leading,spacing:5){
                    Text("鲸鱼娘的大脑").font(.title2.bold())
                    Text(s.status).font(.callout).fixedSize(horizontal:false,vertical:true)
                        .foregroundStyle(s.connected ? ink:Color.secondary)
                }
                Spacer()
                if s.connecting{Button("取消"){s.onDisconnect?()}.disabled(s.savingKey)}
                else if !s.needsAccess{Button("断开连接"){s.onDisconnect?()}.disabled(s.savingKey)}
            }.padding(.horizontal,20).padding(.vertical,10).background(ink.opacity(0.06))
            Divider()
            ScrollView{
                VStack(alignment:.leading,spacing:14){
                    if s.needsAccess{
                        Text("本机就能聊天、查空间和设目标。联网后可用 DeepSeek 对话和分析，按用量计费。")
                            .fixedSize(horizontal:false,vertical:true)
                        if entering || !s.hasFile{
                            Text("DeepSeek API Key").font(.headline)
                            SecureField("以 sk- 开头，请勿输入 Mac 密码",text:$key)
                                .textFieldStyle(.roundedBorder).controlSize(.large)
                            HStack(spacing:12){
                                if s.hasFile{Button("取消"){leaveInput()}.buttonStyle(.link)}
                                Spacer()
                                Button("仅本次连接"){submit(save:false)}.disabled(!canSubmit)
                                Button(s.savingKey ? "正在加密…":"加密保存"){submit(save:true)}.buttonStyle(.borderedProminent).disabled(!canSubmit)
                            }.controlSize(.large)
                            Text("保存后可直接发起清理分析。只存本机，不写钥匙串，不会自动发起付费请求。")
                                .reviewExplanation()
                            Text(verbatim:LocalCredential.location)
                                .reviewNote()
                        }else{
                            HStack(spacing:15){
                                Button(s.savingKey ? "正在保存…":"连接聊天和目标分析"){s.onConnect?()}
                                    .buttonStyle(.borderedProminent)
                                Button("更换密钥…"){entering=true}.buttonStyle(.link)
                                Button("移除…"){s.onRemove?()}.buttonStyle(.link)
                            }.controlSize(.large).disabled(s.savingKey)
                            Text("清理分析可直接使用加密文件。在线聊天可单独连接。\n"+LocalCredential.location)
                                .reviewNote()
                        }
                    }else if !s.keyHint.isEmpty{
                        ReviewRow(Text(s.keyHint)) {
                            if s.stored{Button("移除密钥…"){s.onRemove?()}.buttonStyle(.link).disabled(s.savingKey || s.connecting)}
                        }
                        if s.stored{
                            Toggle("此版本下次启动时静默连接",isOn:Binding(get:{s.automatic},set:{v in
                                BrainConfig.autoConnect=v
                                s.automatic=BrainConfig.autoConnect
                            })).disabled(!s.connected || s.savingKey)
                            Text("更新后需重新选择。读不到密钥时停止，不会申请系统密码。")
                                .reviewNote()
                        }
                    }
                    if s.piPath.isEmpty {
                        Text("在线闲聊需要安装 Pi。清理判断可以单独连接 DeepSeek。")
                            .reviewNote()
                    }
                    Divider()
                    VStack(alignment:.leading,spacing:8){
                        Toggle("DeepSeek 不限额",isOn:Binding(get:{uncapped},set:{value in
                            feePolicy=value ? BrainConfig.explicitChoice:""
                        })).font(.headline).disabled(s.savingKey)
                        if uncapped {
                            Text("仅在你发起时联网，按实际用量计费。闲时互动留在本机，仅本次连接会恢复原先的日预算。")
                                .reviewExplanation()
                        }else{
                        HStack{
                            Text("每日联网预算").font(.headline)
                            Spacer()
                            Picker("每日联网预算",selection:$s.budget){
                                Text("约 ¥0.5").tag(0.07)
                                Text("约 ¥1").tag(0.15)
                                Text("约 ¥3").tag(0.42)
                                Text("约 ¥10").tag(1.4)
                            }.labelsHidden().frame(width:116).onChange(of:s.budget){BrainConfig.dailyBudget=$0}
                        }
                        }
                        ReviewRow(Text(s.spent).reviewNote(),
                            Button("核对匿名清单…"){reviewImport=true}.buttonStyle(.link).disabled(s.savingKey || s.connecting))
                        .sheet(isPresented:$reviewImport){AnonymousReviewView()}
                    }
                    if !uncapped {
                    Toggle("让 AI 决定闲时的动作和回应",isOn:$s.autonomy).onChange(of:s.autonomy){BrainConfig.autonomy=$0}
                    HStack{
                        Text("她自己找事做")
                        Spacer()
                        Picker("主动互动频率",selection:$s.liveliness){
                            Text("安静（6–9 分钟一次）").tag(0)
                            Text("适中（3–5 分钟一次）").tag(1)
                            Text("活泼（1.5–3 分钟一次）").tag(2)
                        }.labelsHidden().frame(width:194).onChange(of:s.liveliness){BrainConfig.liveliness=$0}
                    }.disabled(!s.autonomy)
                    Toggle("让她主动搭话、打招呼和提醒我",isOn:$s.proactive)
                        .onChange(of:s.proactive){BrainConfig.proactive=$0}
                    }
                    Text("联网闲聊会把对话、互动、饱腹度、时间、活动类型和相关记忆发给 DeepSeek。查看菜单时可能包含名称和大小。目标分析另行开启。")
                        .reviewExplanation()
                    if s.connected{
                        Button("让她说句话试试"){s.onTry?()}.disabled(s.savingKey)
                    }
                }.frame(maxWidth:.infinity,alignment:.leading).padding(21)
            }
        }.tint(ink).frame(width:488,height:576)
         .onReceive(NotificationCenter.default.publisher(for:NSWindow.willCloseNotification)){event in
            if let window=event.object as? NSWindow,window.title=="鲸鱼娘的大脑"{leaveInput()}
         }
         .onChange(of:s.needsAccess){v in if !v{leaveInput()}}
         .onDisappear{leaveInput()}
    }
}
