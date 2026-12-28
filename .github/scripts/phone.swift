import UIKit
@main class A: UIResponder, UIApplicationDelegate {
  func application(_ a: UIApplication, configurationForConnecting s: UISceneSession, options: UIScene.ConnectionOptions) -> UISceneConfiguration { let c = UISceneConfiguration(name: nil, sessionRole: s.role); c.delegateClass = S.self; return c } }
class S: UIResponder, UIWindowSceneDelegate { var window: UIWindow?
  func scene(_ s: UIScene, willConnectTo: UISceneSession, options: UIScene.ConnectionOptions) {
    let mode = ProcessInfo.processInfo.environment["MODE"] ?? "0"; let sc = s as! UIWindowScene
    let w = UIWindow(windowScene: sc); let t = UITabBarController()
    let sel = UIColor(red: 1, green: 0.69, blue: 0, alpha: 1), un = UIColor(red: 0.65, green: 0.68, blue: 0.73, alpha: 1), bg = UIColor(red: 0.07, green: 0.07, blue: 0.08, alpha: 1)
    t.viewControllers = ["photo","tag","calendar","house"].map { n in let v = UIViewController(); v.view.backgroundColor = bg
      let sv = UIScrollView(frame: UIScreen.main.bounds); sv.contentSize = CGSize(width: 300, height: 1600); for k in 0..<20 { let l = UILabel(frame: CGRect(x: 30, y: 60 + k * 70, width: 300, height: 30)); l.text = "row \(k)"; l.textColor = .white; sv.addSubview(l) }
      let f = UITextField(frame: CGRect(x: 160, y: 620, width: 160, height: 36)); f.borderStyle = .roundedRect; f.text = "field"; sv.addSubview(f); v.view.addSubview(sv)
      v.tabBarItem = UITabBarItem(title: n, image: UIImage(systemName: n), selectedImage: nil); return UINavigationController(rootViewController: v) }
    let ap = UITabBarAppearance(); ap.configureWithOpaqueBackground(); ap.backgroundColor = bg
    for a in [ap.stackedLayoutAppearance, ap.inlineLayoutAppearance, ap.compactInlineLayoutAppearance] { a.normal.titleTextAttributes = [.foregroundColor: un]; a.normal.iconColor = un; a.selected.titleTextAttributes = [.foregroundColor: sel]; a.selected.iconColor = sel }
    t.tabBar.standardAppearance = ap; t.tabBar.scrollEdgeAppearance = ap; t.tabBar.tintColor = sel
    let box = UIViewController(); box.addChild(t); t.view.frame = w.bounds; t.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]; box.view.addSubview(t.view); t.didMove(toParent: box); w.rootViewController = box
    w.makeKeyAndVisible(); window = w
    DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
      func paint() { for i in t.tabBar.items ?? [] { if let g = i.image { i.selectedImage = g.withTintColor(sel, renderingMode: .alwaysOriginal); i.image = g.withTintColor(un, renderingMode: .alwaysOriginal); i.setTitleTextAttributes([.foregroundColor: sel], for: .selected); i.setTitleTextAttributes([.foregroundColor: un], for: .normal) } } }
      func kids() { for c in t.viewControllers ?? [] { c.overrideUserInterfaceStyle = .light } }
      func views(_ st: UIUserInterfaceStyle) { for c in t.viewControllers ?? [] { c.view.overrideUserInterfaceStyle = st } }
      switch mode {
      case "1": t.overrideUserInterfaceStyle = .dark; paint()
      case "2": t.overrideUserInterfaceStyle = .dark; views(.light); paint()
      case "3": for c in t.viewControllers ?? [] { c.overrideUserInterfaceStyle = .dark }; views(.light); paint()
      case "4": t.traitOverrides.userInterfaceStyle = .dark; views(.light); paint()
      case "5": t.overrideUserInterfaceStyle = .dark; for c in t.viewControllers ?? [] { (c as? UINavigationController)?.topViewController?.view.overrideUserInterfaceStyle = .light }; paint()
      case "6": t.overrideUserInterfaceStyle = .dark; for c in t.viewControllers ?? [] { (c as? UINavigationController)?.topViewController?.overrideUserInterfaceStyle = .light }; paint()
      case "7": t.overrideUserInterfaceStyle = .dark; views(.light)
      case "8": t.tabBar.overrideUserInterfaceStyle = .dark; for c in t.viewControllers ?? [] { c.overrideUserInterfaceStyle = .dark; for v in c.view.subviews { v.overrideUserInterfaceStyle = .light } }; paint()
      default: break }
      DispatchQueue.main.asyncAfter(deadline: .now() + 1) { print("[Tabs] \(mode) ios \(UIDevice.current.systemVersion) t=\(t.traitCollection.userInterfaceStyle.rawValue) bar=\(t.tabBar.traitCollection.userInterfaceStyle.rawValue) win=\(w.traitCollection.userInterfaceStyle.rawValue) sub=\(t.tabBar.subviews.map { "\(type(of: $0)):\($0.traitCollection.userInterfaceStyle.rawValue)" })"); fflush(stdout) }
    } } }
