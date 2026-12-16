import Foundation
import ObjectiveC

/// Forces chronod to reload the widget's timeline immediately.
///
/// `WidgetCenter.reloadTimelines` queues through WidgetKit's budget.
/// `CHSToolServiceConnection` — the tool-service connection the Notification
/// Center uses — asks chronod directly. Private API: degrades to a no-op when
/// the class or selector disappears on a future macOS.
enum ChronoReloader {
    static func reload(kind: String = "WidgetForgeWidget") {
        guard let cls = NSClassFromString("CHSToolServiceConnection") else { return }
        let sharedSel = NSSelectorFromString("sharedInstance")
        // `perform` + `takeUnretainedValue` keeps ARC balanced on the +0 singleton; a C function
        // pointer cast can release it on every call until it's freed.
        guard cls.responds(to: sharedSel),
              let conn = (cls as AnyObject).perform(sharedSel)?.takeUnretainedValue() as? NSObject else { return }
        let sel = NSSelectorFromString("reloadTimelinesOfKind:containedIn:reason:completion:")
        // Only call it with the argument layout we know; a future macOS could change it.
        guard conn.responds(to: sel), let imp = conn.method(for: sel),
              let method = class_getInstanceMethod(type(of: conn), sel),
              let types = method_getTypeEncoding(method).map({ String(cString: $0) }),
              types.filter({ !$0.isNumber }) == "v@:@@@@?" else { return }
        // `v@:@@@@?` — kind, container, reason (all objects) and a completion block. chronod's reply
        // calls the block without a nil check, so passing nil crashes the app on the reply queue.
        typealias Completion = @convention(block) (NSError?) -> Void
        typealias Send = @convention(c) (NSObject, Selector, NSString?, NSString?, NSString?, Completion) -> Void
        unsafeBitCast(imp, to: Send.self)(conn, sel, kind as NSString, nil, "WidgetForge" as NSString) { _ in }
    }
}