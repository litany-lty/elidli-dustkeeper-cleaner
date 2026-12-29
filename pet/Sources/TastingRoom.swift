import SwiftUI

/// A sandbox for tasting every recipe, with no AppModel, file handles or commands.
struct TastingRoom: View {
    let close: () -> Void
    var back = false
    @State var selected: WhaleDish = .jelly
    @State private var order = 0
    @State private var bite = false
    @State private var tasted = false
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduced
    private var dark: Bool { scheme == .dark }
    private var ink:Color { dark ? .mint : Color(red:0.01,green:0.34,blue:0.42) }
    private var group:Int { selected.rawValue / 8 }
    private var page:Binding<Int> {
        Binding(get:{group},set:{ page in
            order = 0
            tasted = false
            bite = false
            selected = WhaleDish.recipes[page*8]
        })
    }
    private func sample(_ dish:WhaleDish) {
        selected = dish
        tasted = false
        bite = false
        order += 1
    }
    private var header:some View {
        ZStack(alignment:.leading) {
            LinearGradient(colors:dark ? [Color(red:0.07,green:0.17,blue:0.23),Color(red:0.13,green:0.31,blue:0.39)] :
                [Color(red:0.93,green:0.98,blue:1),Color(red:0.65,green:0.88,blue:0.94)],startPoint:.topLeading,endPoint:.bottomTrailing)
            Tide()
            VStack(alignment:.leading,spacing:7) {
                Text(selected.source).font(.headline).foregroundStyle(ink)
                Text(selected.name).font(.system(size:29,weight:.bold,design:.rounded))
                Text(tasted ? selected.tastingHint : "挑一样，让我尝一小口。").font(.system(size:14))
                    .frame(width:287,alignment:.leading).fixedSize(horizontal:false,vertical:true)
            }.padding(.leading,32).accessibilityElement(children:.combine)
            PetPortrait(pose:bite ? "aah" : tasted ? (selected == .latte ? "coffee":"joy") : "hungry",animated:true)
                .frame(width:157,height:157).offset(x:451,y:3)
            Button {sample(selected)} label:{
                ZStack {
                    Ellipse().fill(ink.opacity(0.10)).overlay(Ellipse().stroke(ink.opacity(0.18)))
                        .frame(width:110,height:39).offset(y:30)
                    DishArt(dish:selected,size:96).shadow(color:.black.opacity(0.13),radius:4,y:4)
                    .scaleEffect(bite && !reduced ? 0.10:1)
                    .rotationEffect(.degrees(bite && !reduced ? 21:0))
                    .offset(x:bite && !reduced ? 135:0, y:bite && !reduced ? -14:0)
                    .animation(reduced ? nil:.easeInOut(duration:bite ? 0.54:0.22),value:bite)
                    .opacity(bite && !reduced ? 0:1)
                    .animation(reduced ? nil:.easeOut(duration:0.14).delay(bite ? 0.39:0),value:bite)
                }.frame(width:110,height:110)
            }.buttonStyle(.plain).offset(x:326,y:5)
                .accessibilityLabel("试吃"+selected.name)
        }.frame(height:155).clipped()
            .task(id:order) {
                guard order > 0 else {return}
                do {
                    try await Task.sleep(nanoseconds:180_000_000)
                    try Task.checkCancellation()
                    bite = true
                    try await Task.sleep(nanoseconds:570_000_000)
                    try Task.checkCancellation()
                    var transaction = Transaction()
                    transaction.disablesAnimations = true
                    withTransaction(transaction) {
                        tasted = true
                        bite = false
                    }
                } catch {}
            }
    }
    private func tile(_ dish:WhaleDish) -> some View {
        let active = dish == selected
        return Button {sample(dish)} label:{
            VStack(spacing:2) {
                FoodPlate(dish:dish,size:57,selected:active)
                Text(dish.name).font(.system(size:13,weight:.semibold))
                Text(dish.source).font(.system(size:11)).foregroundStyle(.secondary)
            }.padding(.vertical,7).frame(maxWidth:.infinity)
                .background(RoundedRectangle(cornerRadius:15).fill(active ? ink.opacity(dark ? 0.14:0.085):Color.primary.opacity(0.035)))
                .overlay(RoundedRectangle(cornerRadius:15).strokeBorder(active ? ink.opacity(0.75):Color.primary.opacity(0.045),lineWidth:active ? 1.5:1))
                .contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityLabel("试吃"+dish.name+"，"+dish.source)
            .accessibilityAddTraits(active ? .isSelected:[])
    }
    var body:some View {
        VStack(spacing:0) {
            header
            Picker("食物图鉴",selection:page) {
                Text("缓存与副本").tag(0)
                Text("文件与作品").tag(1)
            }.labelsHidden().pickerStyle(.segmented).controlSize(.large)
                .padding(.horizontal,54).frame(height:55)
            LazyVGrid(columns:Array(repeating:GridItem(.flexible(),spacing:10),count:4),spacing:9) {
                ForEach(WhaleDish.recipes.filter{$0.rawValue/8 == group}) { dish in tile(dish) }
            }.padding(.horizontal,25).frame(maxHeight:.infinity)
            HStack {
                Label("图鉴试吃不会移动文件，也不会填饱肚子",systemImage:"leaf")
                    .reviewNote()
                Spacer()
                Button(back ? "返回指南":"完成",action:close).controlSize(.large).keyboardShortcut(.cancelAction)
            }.padding(.horizontal,28).frame(height:59)
        }.frame(width:632,height:502).background(Color(nsColor:.windowBackgroundColor)).tint(ink)
    }
}
