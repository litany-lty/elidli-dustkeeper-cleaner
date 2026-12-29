import AppKit

// Never activate the test app, show a window or address a different process.
// Both data and sent actions are local to a test responder. No real clipboard.
final class ProbeApp:NSApplication {
    var fixture:NSWindow?
    override var keyWindow:NSWindow?{fixture}
    override var mainWindow:NSWindow?{fixture}
}
final class ProbeWindow:NSWindow {
    override var isKeyWindow:Bool{true}
    override var acceptsFirstResponder:Bool{true}
}
final class FixtureEditor:NSView,NSMenuItemValidation {
    var secure=true,editable=true
    var actions=[String]()
    let testBoard="local editing fixture"
    var text=""
    override var acceptsFirstResponder:Bool{true}
    func validateMenuItem(_ item:NSMenuItem)->Bool{
        switch NSStringFromSelector(item.action!) {
        case "paste:","undo:","redo:":return editable
        case "copy:": return !secure
        case "cut:": return !secure && editable
        case "selectAll:":return true
        default:return false
        }
    }
    @objc func paste(_ sender:Any?){text=testBoard;actions.append("paste")}
    @objc func cut(_ sender:Any?){actions.append("cut")}
    @objc func copy(_ sender:Any?){actions.append("copy")}
    @objc func undo(_ sender:Any?){actions.append("undo")}
    @objc func redo(_ sender:Any?){actions.append("redo")}
    override func selectAll(_ sender:Any?){actions.append("selectAll")}
}
let app=ProbeApp.shared as! ProbeApp
app.setActivationPolicy(.accessory)
let win=ProbeWindow(contentRect:NSRect(x:0,y:0,width:300,height:72),styleMask:.borderless,backing:.buffered,defer:false)
app.fixture=win
let editor=FixtureEditor()
win.contentView=editor
precondition(!win.isVisible && win.makeFirstResponder(editor))
let keys:[Character:UInt16]=["v":9,"a":0,"c":8,"x":7,"z":6,"s":1]
func press(_ k:Character,_ flags:NSEvent.ModifierFlags=[.command])->Bool{
    let s=String(k)
    let evt=NSEvent.keyEvent(with:.keyDown,location:.zero,modifierFlags:flags,timestamp:1,windowNumber:win.windowNumber,context:nil,characters:flags.contains(.shift) ? s.uppercased():s,charactersIgnoringModifiers:flags.contains(.shift) ? s.uppercased():s,isARepeat:false,keyCode:keys[k]!)!
    return app.mainMenu?.performKeyEquivalent(with:evt) ?? false
}
precondition(app.mainMenu==nil && !press("v") && !press("a") && editor.actions.isEmpty)
EditingCommands.install(in:app)
EditingCommands.install(in:app)
let main=app.mainMenu!
let menus=main.items.compactMap(\.submenu).filter{$0.title=="编辑"}
precondition(menus.count==1 && menus[0].autoenablesItems)
precondition(menus[0].items.allSatisfy{$0.target==nil})
precondition(press("v") && editor.text==editor.testBoard && press("a"))
_ = press("c")
_ = press("x")
precondition(editor.actions==["paste","selectAll"])
precondition(press("z") && press("z",[.command,.shift]))
precondition(editor.actions==["paste","selectAll","undo","redo"])
precondition(!press("v",[.control]) && !press("s") && !press("v",[.command,.option]))
let other=FixtureEditor()
other.secure=false
win.contentView=other
precondition(win.makeFirstResponder(other) && press("c") && press("x") && press("v"))
precondition(other.actions==["copy","cut","paste"] && editor.actions.count==4)
other.editable=false
_ = press("v")
_ = press("x")
precondition(other.actions==["copy","cut","paste"] && !win.isVisible)
print("Editing shortcuts passed: absent before, single dispatch, focus, validation, undo, redo; isolated responder only.")
