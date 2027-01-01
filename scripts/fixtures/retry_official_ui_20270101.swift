// Offline fixture: real retry declarations and guard fragments are injected verbatim.
// The tiny View DSL below records a tree, NOT UIKit/SwiftUI rendering or observation.
import Foundation

protocol ObservableObject: AnyObject {}
@propertyWrapper struct ObservedObject<Value: ObservableObject> { var wrappedValue: Value }
@propertyWrapper struct Published<Value> { var wrappedValue: Value }

enum ScenePhase { case active, inactive, background }
@MainActor enum FixtureEnvironment {
    static var phase = ScenePhase.active
    static var dismissed = false
}
struct DismissAction { @MainActor func callAsFunction() { FixtureEnvironment.dismissed = true } }
struct EnvironmentValues {
    var dismiss: DismissAction { DismissAction() }
    @MainActor var scenePhase: ScenePhase { FixtureEnvironment.phase }
}
@propertyWrapper struct Environment<Value> {
    let keyPath: KeyPath<EnvironmentValues, Value>
    init(_ path: KeyPath<EnvironmentValues, Value>) { keyPath = path }
    @MainActor var wrappedValue: Value { EnvironmentValues()[keyPath: keyPath] }
}
func AppLocalized(_ value: String) -> String { value }
func AppLocalizedFormat(_ value: String, _ args: CVarArg...) -> String {
    String(format: value, arguments: args)
}

struct Color: Sendable {
    let value: String
    static let orange = Color(value: "orange"), green = Color(value: "green")
    static let red = Color(value: "red"), gray = Color(value: "gray")
    static let primary = Color(value: "primary"), secondary = Color(value: "secondary")
    static let black = Color(value: "black"), yellow = Color(value: "yellow")
    func opacity(_ value: Double) -> Self { Self(value: self.value + "@\(value)") }
}
struct Font {
    enum Weight: String { case semibold, bold, medium }
    enum Design: String { case monospaced }
    let value: String
    static let caption = Font(value: "caption"), subheadline = Font(value: "subheadline")
    static let footnote = Font(value: "footnote")
    static func system(size: Double, weight: Weight? = nil, design: Design? = nil) -> Font {
        Font(value: "system:\(size):\(weight?.rawValue ?? "regular"):\(design?.rawValue ?? "default")")
    }
    func weight(_ value: Weight) -> Font { Font(value: self.value + ":" + value.rawValue) }
}
enum Alignment: String { case leading, center, firstTextBaseline }
enum Edge: String { case horizontal, vertical }
enum Selection { case enabled }
enum TitleMode { case inline }
enum Placement { case confirmationAction }
enum NavigationStyle { case stack }

@MainActor protocol View {
    associatedtype Body: View
    @ViewBuilder var body: Body { get }
    var node: UINode { get }
}
@MainActor struct UINode: View {
    var kind: String
    var text = ""
    var attributes: [String: String] = [:]
    var children: [UINode] = []
    var action: (@MainActor () -> Void)? = nil
    var body: Self { self }
    var node: Self { self }
    func canonical(normalizeOfficialWait: Bool = false) -> String {
        let content = children.map { $0.canonical(normalizeOfficialWait: normalizeOfficialWait) }.joined()
        if kind == "group" && attributes.isEmpty { return content }
        let label = normalizeOfficialWait ? text.replacingOccurrences(of: "Waited ", with: "Planned wait: ") : text
        let attrs = attributes.keys.sorted().map { $0 + "=" + attributes[$0]! }.joined(separator: ",")
        return "<\(kind) \(attrs)>\(label)\(content)</\(kind)>"
    }
    var flattened: [Self] { [self] + children.flatMap(\.flattened) }
    var texts: [String] { flattened.filter { $0.kind == "Text" }.map(\.text) }
}
@resultBuilder @MainActor enum ViewBuilder {
    static func buildExpression<V: View>(_ view: V) -> UINode { view.node }
    static func buildBlock(_ nodes: UINode...) -> UINode { UINode(kind: "group", children: nodes) }
    static func buildOptional(_ node: UINode?) -> UINode { node ?? UINode(kind: "group") }
    static func buildEither(first: UINode) -> UINode { first }
    static func buildEither(second: UINode) -> UINode { second }
}
extension View {
    var node: UINode { body.node }
    func attribute(_ key: String, _ value: String) -> UINode {
        var result = node; result.attributes[key] = value; return result
    }
    func font(_ value: Font) -> UINode { attribute("font", value.value) }
    func foregroundStyle(_ value: Color) -> UINode { attribute("foreground", value.value) }
    func foregroundColor(_ value: Color) -> UINode { foregroundStyle(value) }
    func padding(_ edge: Edge, _ value: Double) -> UINode { attribute("padding." + edge.rawValue, String(value)) }
    func background(_ color: Color) -> UINode { attribute("background", color.value) }
    func clipShape(_ shape: UINode) -> UINode { attribute("clip", shape.kind) }
    func lineLimit(_ limit: Int) -> UINode { attribute("lineLimit", String(limit)) }
    func textSelection(_ value: Selection) -> UINode { attribute("selection", "enabled") }
    func accessibilityLabel(_ value: UINode) -> UINode { attribute("accessibilityLabel", value.text) }
    func navigationTitle(_ value: UINode) -> UINode { attribute("title", value.text) }
    func navigationBarTitleDisplayMode(_ value: TitleMode) -> UINode { attribute("titleMode", "inline") }
    func navigationViewStyle(_ value: NavigationStyle) -> UINode { attribute("navigationStyle", "stack") }
    func toolbar<V: View>(@ViewBuilder _ content: () -> V) -> UINode {
        var result = node; result.children.append(UINode(kind: "Toolbar", children: [content().node])); return result
    }
}
@MainActor func Text(_ value: String) -> UINode { UINode(kind: "Text", text: value) }
@MainActor func Text(verbatim value: String) -> UINode { Text(value) }
@MainActor func Image(systemName: String) -> UINode { UINode(kind: "Image", text: systemName) }
@MainActor func Spacer() -> UINode { UINode(kind: "Spacer") }
@MainActor func Capsule() -> UINode { UINode(kind: "Capsule") }
@MainActor func HStack<V: View>(spacing: Double, @ViewBuilder content: () -> V) -> UINode {
    UINode(kind: "HStack", attributes: ["spacing": String(spacing)], children: [content().node])
}
@MainActor func VStack<V: View>(alignment: Alignment, spacing: Double, @ViewBuilder content: () -> V) -> UINode {
    UINode(kind: "VStack", attributes: ["alignment": alignment.rawValue, "spacing": String(spacing)], children: [content().node])
}
@MainActor func NavigationView<V: View>(@ViewBuilder content: () -> V) -> UINode {
    UINode(kind: "NavigationView", children: [content().node])
}
@MainActor func Group<V: View>(@ViewBuilder content: () -> V) -> UINode { content().node }
@MainActor func List<V: View>(@ViewBuilder content: () -> V) -> UINode {
    UINode(kind: "List", children: [content().node])
}
@MainActor func Section<C: View, H: View, F: View>(@ViewBuilder content: () -> C, @ViewBuilder header: () -> H,
                                                 @ViewBuilder footer: () -> F) -> UINode {
    UINode(kind: "Section", children: [UINode(kind: "Content", children: [content().node]),
        UINode(kind: "Header", children: [header().node]), UINode(kind: "Footer", children: [footer().node])])
}
@MainActor func ForEach<E: Identifiable, V: View>(_ values: [E], @ViewBuilder content: (E) -> V) -> UINode {
    UINode(kind: "ForEach", children: values.map { content($0).node })
}
@MainActor func ToolbarItem<V: View>(placement: Placement, @ViewBuilder content: () -> V) -> UINode {
    UINode(kind: "ToolbarItem", children: [content().node])
}
@MainActor func Button(_ title: String, action: @escaping @MainActor () -> Void) -> UINode {
    UINode(kind: "Button", text: title, action: action)
}
