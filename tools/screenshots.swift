// Renders the README screenshots with Rebord's real interface (web/overlay.html, web/settings.html) in an
// off-screen WebKit view, on a neutral wallpaper, with sample notes. Nothing from the screen is captured.
//
//   swiftc -O tools/screenshots.swift -o /tmp/rebord-shots -framework Cocoa -framework WebKit
//   /tmp/rebord-shots <repo root> <output dir>
// Writes <output dir>/<lang>/<name>.png at 2x.

import Cocoa
import WebKit

let root = URL(fileURLWithPath: CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : ".")
let out = URL(fileURLWithPath: CommandLine.arguments.count > 2 ? CommandLine.arguments[2] : "assets/screenshots")
let web = root.appendingPathComponent("web")
let fr = (NSDictionary(contentsOf: root.appendingPathComponent("Resources/fr.lproj/Localizable.strings")) as? [String: String]) ?? [:]
let frJSON = String(data: try! JSONSerialization.data(withJSONObject: fr), encoding: .utf8)!

struct Shot { let name: String; let page: String; let size: CGSize; let script: (String) -> String }

// A soft macOS-like wallpaper and an empty menu bar, so the tabs sit where they would on a Mac.
func wallpaper(_ lang: String) -> String { let menu = lang == "fr" ? ["Fichier", "Édition", "Présentation", "Fenêtre", "Aide", "lun. 15 déc. 9:41"] : ["File", "Edit", "View", "Window", "Help", "Mon 15 Dec  9:41"]
return """
document.documentElement.style.background = "radial-gradient(900px 600px at 25% 30%, #6a4bc4 0%, transparent 62%), radial-gradient(800px 560px at 70% 85%, #b04a86 0%, transparent 60%), radial-gradient(700px 500px at 95% 10%, #3c5fd0 0%, transparent 60%), linear-gradient(150deg, #2a1f55 0%, #1d1640 50%, #140f2c 100%)";
document.body.style.background = "transparent";
const bar = document.createElement("div");
bar.style.cssText = "position:fixed;left:0;right:0;top:0;height:24px;background:rgba(20,18,32,.55);backdrop-filter:blur(20px);z-index:0;font:600 13px -apple-system;color:#fff;display:flex;align-items:center;gap:20px;padding:0 18px";
bar.innerHTML = '<span style="font-size:15px"></span><span>Finder</span><span style="font-weight:400;opacity:.9">\(menu[0])</span><span style="font-weight:400;opacity:.9">\(menu[1])</span><span style="font-weight:400;opacity:.9">\(menu[2])</span><span style="font-weight:400;opacity:.9">\(menu[3])</span><span style="font-weight:400;opacity:.9">\(menu[4])</span><span style="margin-left:auto;font-weight:500">\(menu[5])</span>';
document.body.prepend(bar);
"""
}

// Off-screen, WebKit doesn't run entrance animations: show the final state (the "due" glows stay on).
let still = """
const st0 = document.createElement('style');
st0.textContent = '*,*::before,*::after{transition:none!important} .card.enter *,.card.swap *,main.enter > *,main.enter .group,main.enter .bar,main.enter .res,.pk,.pills.hello .pill,.c-body > div,.c-body > div::after{animation:none!important}';
document.head.appendChild(st0);
"""

func setLang(_ lang: String) -> String { still + (lang == "fr" ? "i18n.set(\(frJSON), 'fr');" : "i18n.set({}, 'en');") }

func hhmm(_ lang: String, minutesAgo: Int) -> String {
    let d = Date().addingTimeInterval(TimeInterval(-60 * minutesAgo))
    let c = Calendar.current.dateComponents([.hour, .minute], from: d)
    let h = c.hour!, m = c.minute!
    if lang == "fr" { return "\(h)h\(String(format: "%02d", m))" }
    return "\(h % 12 == 0 ? 12 : h % 12):\(String(format: "%02d", m))\(h >= 12 ? "pm" : "am")"
}

func stickies(_ lang: String) -> String {
    let en = lang == "en"
    let quick = en
        ? "<div><b>Lisbon trip</b></div><div class=\\\"b\\\">Book by Friday</div><div class=\\\"b\\\">Hotel in Alfama, €110 a night</div><div class=\\\"b\\\">Taxi to the airport at 6am</div><div><br></div><div class=\\\"t\\\">Pack the charger and the passport</div><div class=\\\"t\\\" data-done=\\\"1\\\">Renew the travel insurance</div>"
        : "<div><b>Voyage à Lisbonne</b></div><div class=\\\"b\\\">Réserver avant vendredi</div><div class=\\\"b\\\">Hôtel dans l'Alfama, 110 € la nuit</div><div class=\\\"b\\\">Taxi pour l'aéroport à 6h</div><div><br></div><div class=\\\"t\\\">Prendre le chargeur et le passeport</div><div class=\\\"t\\\" data-done=\\\"1\\\">Renouveler l'assurance voyage</div>"
    let todo = en
        ? "<div class=\\\"t\\\" data-done=\\\"1\\\">Pay the electricity bill</div><div class=\\\"t\\\">Buy oat milk</div><div class=\\\"t\\\">Send Kate the invoice today at \(hhmm(lang, minutesAgo: 20))</div><div class=\\\"t\\\">Call mom tomorrow 5pm</div><div class=\\\"t\\\">Book the dentist on friday at 10am</div>"
        : "<div class=\\\"t\\\" data-done=\\\"1\\\">Payer la facture d'électricité</div><div class=\\\"t\\\">Acheter du lait d'avoine</div><div class=\\\"t\\\">Envoyer la facture à Kate aujourd'hui à \(hhmm(lang, minutesAgo: 20))</div><div class=\\\"t\\\">Appeler maman demain à 17h</div><div class=\\\"t\\\">Prendre rendez-vous chez le dentiste vendredi à 10h</div>"
    let ideas = en
        ? "<div><b>App ideas</b></div><div>A drawer on the side of the screen, for everything I need right now.</div><div><br></div><div class=\\\"b\\\">Talk to it instead of typing</div><div class=\\\"b\\\">Tabs that glow when something is due</div><div class=\\\"b\\\">Put the tabs on any side</div>"
        : "<div><b>Idées d'app</b></div><div>Un tiroir sur le côté de l'écran, pour tout ce dont j'ai besoin maintenant.</div><div><br></div><div class=\\\"b\\\">Lui parler au lieu de taper</div><div class=\\\"b\\\">Des onglets qui brillent à l'échéance</div><div class=\\\"b\\\">Les onglets sur n'importe quel côté</div>"
    let groceries = en ? "<div class=\\\"t\\\">Eggs</div><div class=\\\"t\\\">Bread</div><div class=\\\"t\\\" data-done=\\\"1\\\">Basil</div>"
                       : "<div class=\\\"t\\\">Œufs</div><div class=\\\"t\\\">Pain</div><div class=\\\"t\\\" data-done=\\\"1\\\">Basilic</div>"
    let n = en ? ["Quick", "To do", "Ideas", "Groceries"] : ["Rapide", "À faire", "Idées", "Courses"]
    return """
    [{"id":"q","name":"\(n[0])","c":"#F0B43C","html":"\(quick)"},
     {"id":"t","name":"\(n[1])","c":"#4A9BF0","html":"\(todo)"},
     {"id":"i","name":"\(n[2])","c":"#4CC77A","html":"\(ideas)"},
     {"id":"g","name":"\(n[3])","c":"#F07A55","html":"\(groceries)"}]
    """
}

func overlay(_ lang: String, settings: String, then: String) -> String {
    """
    \(wallpaper(lang))
    \(setLang(lang))
    R.insets({top:24,bottom:0,left:0,right:0});
    R.boot({v:2,settings:Object.assign({side:'right',pos:30,hideNames:false,open:'click',size:1,font:0,theme:'dark',lang:'\(lang)'}, \(settings)),stickies:\(stickies(lang)),archived:[]}, null);
    \(then)
    """
}

let settingsState = """
{settings:{side:'right',pos:30,open:'click',hideNames:false,size:1,font:0,theme:'dark',lang:'LANG',sync:{on:true,exclude:[]},tagged:{on:true,tag:'rebord'},
  shortcuts:{open:{label:'⌃⌥N'},hide:{label:'⌃⌥H'},voice:{label:'⌃⌥Space'}}},
 stickies:[{id:'q',name:'Quick',c:'#F0B43C',html:'<div>Lisbon trip</div>',updated:Date.now()-120000},{id:'t',name:'To do',c:'#4A9BF0',html:'<div class="t">Buy oat milk</div>',updated:Date.now()-3600000},{id:'i',name:'Ideas',c:'#4CC77A',html:'<div>A drawer on the side</div>',updated:Date.now()-86400000}],archived:[]}
"""

func settings(_ lang: String, section: String, extra: String = "") -> String {
    """
    \(setLang(lang))
    const sh = document.createElement('div');
    sh.innerHTML = '<i style="background:#FF5F57"></i><i style="background:#FEBC2E"></i><i style="background:#28C840"></i>';
    sh.style.cssText = 'position:fixed;left:16px;top:16px;display:flex;gap:8px;z-index:9';
    [...sh.children].forEach(i => i.style.cssText += ';width:12px;height:12px;border-radius:50%;display:block');
    document.body.appendChild(sh);
    const st = \(settingsState.replacingOccurrences(of: "LANG", with: lang));
    S.state(st, Object.assign({screens:[], langs:[], version:'1.1.0', login:true,
      sync:{notes:'ok',reminders:'ok',tagged:'ok',taggedCount:3,lastSync:Date.now()-120000},
      update:{installed:'1.1.0 (build 2)', auto:true, lastChecked:Date.now()-600000, state:'idle'}}, \(extra.isEmpty ? "{}" : extra)));
    S.go('\(section)');
    """
}

let releaseNotes = "## English\\n### Build 3\\n- **Faster tabs**: the names slide out sooner.\\n- **Reminders**: a task can repeat every week.\\n\\n## Français\\n### Build 3\\n- **Onglets plus rapides** : les noms sortent plus vite.\\n- **Rappels** : une tâche peut se répéter chaque semaine."

func shots(_ lang: String) -> [Shot] {
    let wide = CGSize(width: 1280, height: 800)
    return [
        Shot(name: "hero", page: "overlay.html", size: wide, script: { l in overlay(l, settings: "{}", then: "R.command({type:'open',id:'q'});") }),
        Shot(name: "names", page: "overlay.html", size: wide, script: { l in overlay(l, settings: "{}", then: "R.command({type:'tour',step:'names'});") }),
        Shot(name: "tasks", page: "overlay.html", size: wide, script: { l in overlay(l, settings: "{}", then: "R.command({type:'open',id:'t'});") }),
        Shot(name: "anyside", page: "overlay.html", size: wide, script: { l in overlay(l, settings: "{side:'top',pos:42}", then: "R.command({type:'tour',step:'names'});") }),
        Shot(name: "light", page: "overlay.html", size: wide, script: { l in overlay(l, settings: "{theme:'light',side:'left',pos:35}", then: "R.command({type:'open',id:'i'});") }),
        Shot(name: "settings-general", page: "settings.html", size: CGSize(width: 900, height: 580), script: { l in settings(l, section: "general") }),
        Shot(name: "settings-iphone", page: "settings.html", size: CGSize(width: 900, height: 580), script: { l in settings(l, section: "iphone") }),
        Shot(name: "settings-updates", page: "settings.html", size: CGSize(width: 900, height: 580), script: { l in
            settings(l, section: "updates", extra: "{update:{installed:'1.1.0 (build 2)',auto:true,lastChecked:Date.now()-30000,state:'available',version:'1.2.0 (build 3)',notes:\"\(releaseNotes)\"}}") }),
    ]
}

final class Renderer: NSObject, WKNavigationDelegate {
    var queue: [(String, Shot)] = []
    let window = NSWindow(contentRect: NSRect(x: -20000, y: -20000, width: 1280, height: 800), styleMask: [.borderless], backing: .buffered, defer: false)
    var view: WKWebView!
    var current: (String, Shot)?

    func start() {
        queue = ["en", "fr"].flatMap { l in shots(l).map { (l, $0) } }
        next()
    }

    func next() {
        guard !queue.isEmpty else { NSApp.terminate(nil); return }
        current = queue.removeFirst()
        let (_, shot) = current!
        let cfg = WKWebViewConfiguration()
        view = WKWebView(frame: NSRect(origin: .zero, size: shot.size), configuration: cfg)
        view.setValue(false, forKey: "drawsBackground")
        view.navigationDelegate = self
        window.setContentSize(shot.size)
        window.contentView = view
        window.orderFrontRegardless()
        view.loadFileURL(web.appendingPathComponent(shot.page), allowingReadAccessTo: web)
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        let (lang, shot) = current!
        webView.evaluateJavaScript(shot.script(lang)) { _, err in
            if let err { print("JS error in \(lang)/\(shot.name): \(err)") }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) { self.snap() }
        }
    }

    func snap() {
        let (lang, shot) = current!
        let c = WKSnapshotConfiguration()
        c.snapshotWidth = NSNumber(value: Double(shot.size.width * 2))
        view.takeSnapshot(with: c) { img, err in
            guard let img, let tiff = img.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff),
                  let png = rep.representation(using: .png, properties: [:]) else { print("snapshot failed: \(String(describing: err))"); self.next(); return }
            let dir = out.appendingPathComponent(lang)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try? png.write(to: dir.appendingPathComponent("\(shot.name).png"))
            print("wrote \(lang)/\(shot.name).png")
            self.next()
        }
    }
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let renderer = Renderer()
DispatchQueue.main.async { renderer.start() }
app.run()
