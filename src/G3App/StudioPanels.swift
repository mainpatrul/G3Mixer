import SwiftUI

struct PanelButton: ButtonStyle {
    @Environment(\.isEnabled) private var enabled
    func makeBody(configuration:Configuration) -> some View {
        configuration.label.font(.system(size:12,weight:.medium))
            .padding(.horizontal,10).padding(.vertical,6)
            .background(.white.opacity(configuration.isPressed ? 0.19 : 0.085),in:RoundedRectangle(cornerRadius:7))
            .opacity(enabled ? 1 : 0.45).contentShape(Rectangle())
    }
}

struct PanelSwitch: ToggleStyle {
    @Environment(\.isEnabled) private var enabled
    func makeBody(configuration:Configuration) -> some View {
        Button { configuration.isOn.toggle() } label: {
            HStack(spacing:8) {
                configuration.label
                Capsule().fill(configuration.isOn ? Color.yellow : Color.white.opacity(0.15))
                    .frame(width:33,height:19)
                    .overlay(alignment:configuration.isOn ? .trailing : .leading) {
                        Circle().fill(configuration.isOn ? Color.black : .white).frame(width:13,height:13).padding(3)
                    }
            }.contentShape(Rectangle()).opacity(enabled ? 1 : 0.5)
        }.buttonStyle(.plain)
        .accessibilityValue(configuration.isOn ? g3Text("Вкл","On") : g3Text("Выкл","Off"))
    }
}

struct PanelMenu: MenuStyle {
    func makeBody(configuration:Configuration) -> some View {
        Menu(configuration).menuStyle(.borderlessButton).padding(.horizontal,9).padding(.vertical,6)
            .background(.white.opacity(0.08),in:RoundedRectangle(cornerRadius:7))
    }
}

struct BandGraph: View {
    @Binding var bands:[Float]
    @State private var active:Int?
    static func level(_ y:CGFloat) -> Float { Float(max(-12,min(12,((78-y)/5).rounded()))) }
    private func point(_ i:Int, _ width:CGFloat) -> CGPoint {
        CGPoint(x:(CGFloat(i)+0.5)*width/10,y:78-CGFloat(bands[i])*5)
    }
    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width
            ZStack(alignment:.topLeading) {
                Canvas { ctx,size in
                    for y in [18,48,78,108,138] {
                        var grid = Path()
                        grid.move(to:CGPoint(x:0,y:y))
                        grid.addLine(to:CGPoint(x:size.width,y:CGFloat(y)))
                        ctx.stroke(grid,with:.color(.white.opacity(y == 78 ? 0.32 : 0.08)))
                    }
                    var line = Path()
                    line.addLines(bands.indices.map { point($0,size.width) })
                    ctx.stroke(line,with:.color(.yellow),lineWidth:2)
                    line.addLine(to:CGPoint(x:size.width*0.95,y:146))
                    line.addLine(to:CGPoint(x:size.width*0.05,y:146))
                    line.closeSubpath()
                    ctx.fill(line,with:.linearGradient(Gradient(colors:[.yellow.opacity(0.23),.clear]),startPoint:.zero,endPoint:CGPoint(x:0,y:146)))
                }
                ForEach(bands.indices,id:\.self) { i in
                    let hz = Int(MicDSP.hz[i])
                    let pos = point(i,w)
                    Circle().fill(active == i ? Color.white : .yellow).frame(width:12,height:12)
                        .position(pos).accessibilityLabel("\(hz) Hz").accessibilityValue("\(Int(bands[i])) dB")
                        .accessibilityAdjustableAction { dir in bands[i] = min(12,max(-12,bands[i]+(dir == .increment ? 1 : -1))) }
                    Text(String(format:"%+d",Int(bands[i]))).foregroundStyle(.yellow).position(x:pos.x,y:pos.y-13)
                    Text(hz >= 1000 ? "\(hz/1000)k" : "\(hz)").foregroundStyle(.secondary).position(x:pos.x,y:158)
                }
            }.font(.caption.monospacedDigit()).contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance:0).onChanged { event in
                guard w > 0, event.startLocation.y <= 146 else { return }
                let index = active ?? min(9,max(0,Int(event.startLocation.x*10/w)))
                active = index
                let db = Self.level(event.location.y)
                if bands[index] != db { bands[index] = db }
            }.onEnded { _ in active = nil })
        }.frame(height:170).padding(7).background(.black.opacity(0.23),in:RoundedRectangle(cornerRadius:10))
    }
}

// Static transfer functions. Attack and release are applied by the audio engine.
struct TransferPlot: View {
    let value:Dynamics
    let gate:Bool
    static func output(_ x:Float,_ d:Dynamics,_ gate:Bool) -> Float {
        if gate && x < d.gateDB { return -84 }
        let y = d.compressor && x > d.threshold ? d.threshold + (x-d.threshold)/max(1,d.ratio) : x
        return d.limiter ? min(y,d.ceiling) : y
    }
    var body: some View {
        VStack(alignment:.leading,spacing:6) {
            Text(g3Text("Вход → выход, дБ","Input → output, dB")).font(.caption)
            Canvas { ctx,size in
                func point(_ x:Float,_ y:Float) -> CGPoint {
                    CGPoint(x:size.width*CGFloat((x+84)/84),y:size.height*CGFloat(-y/84))
                }
                func line(_ p:CGPoint,_ q:CGPoint,_ c:Color) {
                    var path = Path()
                    path.move(to:p)
                    path.addLine(to:q)
                    ctx.stroke(path,with:.color(c))
                }
                for n in stride(from:Float(-84),through:0,by:12) {
                    line(point(n,-84),point(n,0),.white.opacity(0.1))
                    line(point(-84,n),point(0,n),.white.opacity(0.1))
                }
                if gate { line(point(value.gateDB,-84),point(value.gateDB,0),.cyan) }
                if value.compressor { line(point(value.threshold,-84),point(value.threshold,0),.purple) }
                if value.limiter { line(point(-84,value.ceiling),point(0,value.ceiling),.red) }
                var path = Path()
                path.addLines((-336...0).map { n in
                    let level = Float(n)/4
                    return point(level,Self.output(level,value,gate))
                })
                ctx.stroke(path,with:.color(.yellow),lineWidth:2)
            }.frame(height:123)
            HStack { Text("−84"); Spacer(); Text("−42"); Spacer(); Text("0") }.font(.caption2).foregroundStyle(.secondary)
        }.padding(10).frame(width:193).background(.black.opacity(0.2),in:RoundedRectangle(cornerRadius:9))
    }
}

extension Insert {
    static func reordered(_ list:[Insert],from source:UUID,to target:UUID) -> [Insert]? {
        guard source != target, let i = list.firstIndex(where:{$0.id == source}),
              let j = list.firstIndex(where:{$0.id == target}) else { return nil }
        var copy = list
        let moving = copy.remove(at:i)
        copy.insert(moving,at:j)
        return copy
    }
}

struct EffectSlot<Content:View>: View {
    let chain:[Insert]
    let fx:Insert
    let locked:Bool
    let save:([Insert])->Void
    @ViewBuilder let content:()->Content
    @State private var targeted = false
    var body: some View {
        HStack(spacing:7) {
            let index = chain.firstIndex(where:{$0.id == fx.id}) ?? 0
            VStack(spacing:6) {
                Text(String(format:"%02d",index+1)).monospacedDigit()
                Image(systemName:locked ? "lock" : "line.3.horizontal")
            }.font(.caption.bold()).foregroundStyle(fx.bypass ? Color.gray : .yellow)
                .frame(width:32).padding(.vertical,8).contentShape(Rectangle())
                .draggable(locked ? "" : fx.id.uuidString).allowsHitTesting(!locked)
            content()
        }.background(targeted && !locked ? Color.yellow.opacity(0.14) : .clear,in:RoundedRectangle(cornerRadius:10))
        .dropDestination(for:String.self) { items,_ in
            guard !locked, let raw = items.first, let id = UUID(uuidString:raw),
                  let result = Insert.reordered(chain,from:id,to:fx.id) else { return false }
            save(result)
            return true
        } isTargeted: { targeted = $0 }
    }
}

struct PanelChoice<Value:Hashable>: View {
    let title:String
    @Binding var selection:Value
    let options:[(Value,String)]
    var fallback = "—"
    var body: some View {
        HStack(spacing:8) {
            if !title.isEmpty { Text(title) }
            Menu {
                ForEach(options,id:\.0) { item in
                    Button { selection = item.0 } label: {
                        if selection == item.0 { Label(item.1,systemImage:"checkmark") }
                        else { Text(item.1) }
                    }
                }
            } label: {
                Text(options.first(where:{$0.0 == selection})?.1 ?? fallback)
                    .lineLimit(1).frame(minWidth:65,alignment:.leading)
            }.menuStyle(PanelMenu()).fixedSize().accessibilityLabel(title)
        }
    }
}

// A profile preview. Only the nine known color zones and the ring send commands.
struct G3LightingPanel: View {
    @Binding var zone:Int
    let tint:(Int)->Color
    let name:(Int)->String
    let positions:[Int?]
    let mode:Int
    let modes:[(Int,String)]
    let setMode:(Int)->Void

    private func key(_ i:Int, icon:String? = nil) -> some View {
        let c = tint(i)
        return Button { zone = i } label: {
            ZStack {
                RoundedRectangle(cornerRadius:7).fill(c.opacity(0.13))
                if let icon { Image(systemName:icon) }
                else { Text(name(i)).bold().font(.caption) }
            }
            .foregroundStyle(c).frame(width:40,height:26)
            .overlay(RoundedRectangle(cornerRadius:7).stroke(zone == i ? Color.white : c.opacity(0.65),lineWidth:zone == i ? 2 : 1))
            .shadow(color:c.opacity(0.3),radius:4)
        }.buttonStyle(.plain).help(name(i)).accessibilityLabel(name(i))
    }
    @State private var showModes = false
    private var dial:some View {
        let fixed:[Color] = [.orange,.green,.purple,.red]
        let c:Color = mode < 0 ? .gray : fixed[max(0,mode-3)%4]
        let stops:[Color] = (0...2).contains(mode) ? [.orange,.pink,.purple,.cyan,.orange] : [c,c]
        return Button { showModes.toggle() } label: {
            Circle().fill(LinearGradient(colors:[.white.opacity(0.25),.black],startPoint:.topLeading,endPoint:.bottomTrailing))
                .overlay(Circle().strokeBorder(AngularGradient(colors:stops,center:.center),lineWidth:3).opacity(mode == -1 ? 0.1 : 1))
                .overlay(Capsule().fill(.white).frame(width:3,height:9).offset(y:-19))
                .frame(width:60,height:60).contentShape(Circle())
        }.buttonStyle(.plain)
        .help(g3Text("Световое кольцо","Light ring"))
        .accessibilityLabel(g3Text("Световое кольцо","Light ring"))
        .popover(isPresented:$showModes) {
            VStack(alignment:.leading,spacing:4) {
                ForEach(modes,id:\.0) { item in
                    Button {
                        setMode(item.0)
                        showModes = false
                    } label: {
                        Label(item.1,systemImage:mode == item.0 ? "checkmark.circle.fill" : "circle")
                    }.buttonStyle(.plain)
                }
            }.padding()
        }
    }
    var body:some View {
        HStack(spacing:18) {
            VStack(spacing:12) {
                HStack(spacing:14) {
                    Text("G3").font(.headline.weight(.black)).foregroundStyle(.secondary)
                    key(0,icon:"antenna.radiowaves.left.and.right")
                    key(1,icon:"headphones")
                    key(2,icon:"bubble.left.fill")
                }
                HStack(spacing:12) {
                    ForEach(0..<4,id:\.self) { i in
                        VStack(spacing:9) {
                            let percent = positions.indices.contains(i) ? positions[i] ?? 50 : 50
                            ZStack {
                                Capsule().fill(.black).frame(width:6,height:75)
                                ForEach(0..<7,id:\.self) { n in
                                    Rectangle().fill(.white.opacity(0.3)).frame(width:4,height:1).offset(x:-11,y:CGFloat(n-3)*10)
                                }
                                RoundedRectangle(cornerRadius:3)
                                    .fill(LinearGradient(colors:[.white,.gray,.white],startPoint:.top,endPoint:.bottom))
                                    .frame(width:31,height:15).overlay(Rectangle().fill(.black).frame(height:2))
                                    .offset(y:CGFloat(50-percent)*0.61)
                            }.frame(width:40,height:78)
                            key(i.isMultiple(of:2) ? 3 : 4,icon:i.isMultiple(of:2) ? "speaker.slash.fill" : "speaker.wave.2.fill")
                        }
                    }
                }
            }
            Divider().frame(height:134)
            VStack(spacing:10) {
                dial
                HStack { key(5); key(6) }
                HStack { key(7); key(8) }
            }
        }.padding(17)
         .background(LinearGradient(colors:[Color(white:0.19),Color(white:0.065)],startPoint:.topLeading,endPoint:.bottomTrailing),in:RoundedRectangle(cornerRadius:18))
         .overlay(RoundedRectangle(cornerRadius:18).stroke(.white.opacity(0.14)))
    }
}
