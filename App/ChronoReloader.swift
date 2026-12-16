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
        guard cls.responds(to: sharedSel),
              let sharedImp = class_getMethodImplementation(cls, sharedSel) else { return }
        typealias Shared = @convention(c) (AnyClass, Selector) -> NSObject?
        guard let conn = unsafeBitCast(sharedImp, to: Shared.self)(cls, sharedSel) else { return }
        let sel = NSSelectorFromString("reloadTimelinesOfKind:containedIn:reason:completion:")
        guard conn.responds(to: sel), let imp = conn.method(for: sel) else { return }
        typealias Send = @convention(c) (NSObject, Selector, String?, String?, Int64, AnyObject?) -> Void
        unsafeBitCast(imp, to: Send.self)(conn, sel, kind, nil, 0, nil)
    }
}