import Foundation

private func stub(_ f: String = #function) -> Never { fatalError("AppleStubs: \(f) is a Linux type-check stub") }

// MARK: views

@MainActor public protocol View {
    associatedtype Body: View
    @ViewBuilder var body: Body { get }
}

extension Never: View {
    public var body: Never { return stub() }
}

/// Every stub view and modifier result. Real SwiftUI returns specific types; callers here only rely on `some View`.
public struct StubView: View {
    nonisolated public init() {}
    public var body: Never { return stub() }
}

@resultBuilder public enum ViewBuilder {
    public static func buildBlock<each C: View>(_ content: repeat each C) -> StubView { StubView() }
    public static func buildOptional(_ c: StubView?) -> StubView { StubView() }
    public static func buildEither(first: StubView) -> StubView { StubView() }
    public static func buildEither(second: StubView) -> StubView { StubView() }
    public static func buildLimitedAvailability(_ c: StubView) -> StubView { StubView() }
}

public struct Text: View {
    public enum TruncationMode: Sendable { case head, tail, middle }
    public init<S: StringProtocol>(_ content: S) {}
    public init(verbatim content: String) {}
    public var body: Never { return stub() }
}

public struct Image: View {
    public init(systemName: String) {}
    public init(nsImage: NSImage) {}
    public var body: Never { return stub() }
}

public struct Button<Label: View>: View {
    public init(action: @escaping @MainActor () -> Void, @ViewBuilder label: () -> Label) {}
    public var body: Never { return stub() }
}
extension Button where Label == Text {
    public init<S: StringProtocol>(_ title: S, action: @escaping @MainActor () -> Void) {}
    public init<S: StringProtocol>(_ title: S, role: ButtonRole?, action: @escaping @MainActor () -> Void) {}
}
public struct ButtonRole: Equatable, Sendable {
    public static let destructive = ButtonRole(), cancel = ButtonRole()
}

public struct Label<Title: View, Icon: View>: View {
    public init(@ViewBuilder title: () -> Title, @ViewBuilder icon: () -> Icon) {}
    public var body: Never { return stub() }
}
extension Label where Title == Text, Icon == Image {
    public init<S: StringProtocol>(_ title: S, systemImage name: String) {}
}

public struct ContentUnavailableView<L: View, D: View, A: View>: View {
    public init(@ViewBuilder label: () -> L, @ViewBuilder description: () -> D, @ViewBuilder actions: () -> A) {}
    public var body: Never { return stub() }
}
extension ContentUnavailableView where L == Label<Text, Image>, D == Text, A == EmptyView {
    public static func search(text: String) -> StubView { StubView() }
    public init<S: StringProtocol>(_ title: S, systemImage name: String, description: Text? = nil) {}
}
public struct EmptyView: View { public init() {}; public var body: Never { return stub() } }

public struct TabView<Content: View>: View {
    public init(@ViewBuilder content: () -> Content) {}
    public var body: Never { return stub() }
}
public struct Tab<Content: View>: View {
    public init<S: StringProtocol>(_ title: S, systemImage: String, @ViewBuilder content: () -> Content) {}
    public var body: Never { return stub() }
}
public struct Menu<Content: View>: View {
    public init<S: StringProtocol>(_ title: S, @ViewBuilder content: () -> Content) {}
    public init<L: View>(@ViewBuilder content: () -> Content, @ViewBuilder label: () -> L) {}
    public var body: Never { return stub() }
}
public struct DisclosureGroup<Content: View>: View {
    public init<S: StringProtocol>(_ title: S, isExpanded: Binding<Bool>, @ViewBuilder content: () -> Content) {}
    public init<L: View>(isExpanded: Binding<Bool>, @ViewBuilder content: () -> Content, @ViewBuilder label: () -> L) {}
    public var body: Never { return stub() }
}

public enum HorizontalAlignment: Sendable { case leading, center, trailing }
public enum VerticalAlignment: Sendable { case top, center, bottom, firstTextBaseline }
public struct Alignment: Sendable {
    public static let leading = Alignment(), center = Alignment(), trailing = Alignment(), top = Alignment()
}

public struct VStack<Content: View>: View {
    public init(alignment: HorizontalAlignment = .center, spacing: CGFloat? = nil, @ViewBuilder content: () -> Content) {}
    public var body: Never { return stub() }
}
public struct HStack<Content: View>: View {
    public init(alignment: VerticalAlignment = .center, spacing: CGFloat? = nil, @ViewBuilder content: () -> Content) {}
    public var body: Never { return stub() }
}
public struct ScrollView<Content: View>: View {
    public init(@ViewBuilder content: () -> Content) {}
    public var body: Never { return stub() }
}
public struct NavigationStack<Content: View>: View {
    public init(@ViewBuilder root: () -> Content) {}
    public var body: Never { return stub() }
}
public enum ToolbarItemPlacement { case automatic, cancellationAction, confirmationAction }
public struct ToolbarItem<Content: View>: View {
    public init(placement: ToolbarItemPlacement = .automatic, @ViewBuilder content: () -> Content) {}
    public var body: Never { return stub() }
}
public enum SubmitLabel { case done }
extension SubmitTriggers { public static let search = Self(rawValue: 2) }
extension View {
    public func submitLabel(_ label: SubmitLabel) -> StubView { StubView() }
    public func navigationTitle(_ title: String) -> StubView { StubView() }
    public func toolbar<Content: View>(@ViewBuilder content: () -> Content) -> StubView { StubView() }
}
public struct Group<Content: View>: View {
    public init(@ViewBuilder content: () -> Content) {}
    public var body: Never { return stub() }
}
public struct ZStack<Content: View>: View {
    public init(alignment: Alignment = .center, @ViewBuilder content: () -> Content) {}
    public var body: Never { return stub() }
}
extension Alignment { public static let bottomTrailing = Alignment() }
public struct List<Content: View>: View {
    public init<Data: RandomAccessCollection, ID: Hashable>(_ data: Data, id: KeyPath<Data.Element, ID>,
        @ViewBuilder rowContent: @escaping (Data.Element) -> Content) {}
    public init(@ViewBuilder content: () -> Content) {}
    public init<V: Hashable>(selection: Binding<V?>, @ViewBuilder content: () -> Content) {}
    public var body: Never { return stub() }
}
public struct Form<Content: View>: View {
    public init(@ViewBuilder content: () -> Content) {}
    public var body: Never { return stub() }
}
public struct Section<Content: View>: View {
    public init<S: StringProtocol>(_ title: S, @ViewBuilder content: () -> Content) {}
    public init(@ViewBuilder content: () -> Content) {}
    public init<H: View, F: View>(@ViewBuilder content: () -> Content, @ViewBuilder header: () -> H, @ViewBuilder footer: () -> F) {}
    public init<F: View>(@ViewBuilder content: () -> Content, @ViewBuilder footer: () -> F) {}
    public var body: Never { return stub() }
}
public struct Spacer: View { public init() {}; public init(minLength: CGFloat?) {}; public var body: Never { return stub() } }
public struct Divider: View { public init() {}; public var body: Never { return stub() } }

public struct ForEach<Data: RandomAccessCollection, ID: Hashable, Content: View>: View {
    public init(_ data: Data, id: KeyPath<Data.Element, ID>, @ViewBuilder content: @escaping (Data.Element) -> Content) {}
    public var body: Never { return stub() }
}
extension ForEach where Data.Element: Identifiable, ID == Data.Element.ID {
    public init(_ data: Data, @ViewBuilder content: @escaping (Data.Element) -> Content) {}
}

public struct Toggle: View {
    public init<S: StringProtocol>(_ title: S, isOn: Binding<Bool>) {}
    public init<L: View>(isOn: Binding<Bool>, @ViewBuilder label: () -> L) {}
    public var body: Never { return stub() }
}
public struct TextField: View {
    public init<S: StringProtocol>(_ title: S, text: Binding<String>, prompt: Text? = nil) {}
    public var body: Never { return stub() }
}
public struct SecureField: View {
    public init<S: StringProtocol>(_ title: S, text: Binding<String>) {}
    public var body: Never { return stub() }
}
public struct Picker<SelectionValue: Hashable, Content: View>: View {
    public init<S: StringProtocol>(_ title: S, selection: Binding<SelectionValue>, @ViewBuilder content: () -> Content) {}
    public var body: Never { return stub() }
}
public struct ProgressView: View {
    public init<S: StringProtocol>(_ title: S) {}
    public init() {}
    public init<V: BinaryFloatingPoint>(value: V?, total: V = 1.0) {}
    public init<S: StringProtocol, V: BinaryFloatingPoint>(_ title: S, value: V?, total: V = 1.0) {}
    public var body: Never { return stub() }
}
public struct LabeledContent: View {
    public init<S: StringProtocol, V: StringProtocol>(_ title: S, value: V) {}
    public var body: Never { return stub() }
}

// MARK: styles, fonts, shortcuts

public struct Font: Sendable {
    public enum Weight { case medium, semibold, bold }
    public static func system(size: CGFloat, weight: Weight, design: Design = .default) -> Font { Font() }
    public func bold() -> Font { self }
    public func weight(_ weight: Weight) -> Font { self }
    public static let subheadline = Font(), title3 = Font()
    public func monospaced() -> Font { self }
    public enum TextStyle: Sendable { case largeTitle, title, headline, body, callout, caption, caption2, footnote }
    public enum Design: Sendable { case `default`, monospaced, rounded, serif }
    public static let headline = Font(), body = Font(), callout = Font(), caption = Font(), caption2 = Font(), title = Font(), title2 = Font()
    public static func system(_ style: TextStyle, design: Design? = nil) -> Font { Font() }
}

public enum TextFieldStyle { case roundedBorder }
public enum RoundedCornerStyle { case circular, continuous }
public enum NSColor { case windowBackgroundColor }
public enum UnitPoint { case top, bottom }
public struct LinearGradient: ShapeStyle {
    public init(colors: [Color], startPoint: UnitPoint, endPoint: UnitPoint) {}
}
public protocol InsettableShape {}
extension InsettableShape {
    public func fill<S: ShapeStyle>(_ style: S) -> StubView { StubView() }
    public func strokeBorder<S: ShapeStyle>(_ style: S, lineWidth: CGFloat) -> StubView { StubView() }
}
public struct Circle: InsettableShape { public init() {} }
public struct RoundedRectangle: InsettableShape {
    public init(cornerRadius: CGFloat, style: RoundedCornerStyle = .circular) {}
}
public protocol ShapeStyle: Sendable {}
public struct HierarchicalShapeStyle: ShapeStyle { public static let primary = Self(), secondary = Self(), tertiary = Self() }
public struct Color: ShapeStyle {
    private init() {}
    public init(red: Double, green: Double, blue: Double, opacity: Double = 1) {}
    public init(nsColor: NSColor) {}
    public static let white = Color(), clear = Color()
    public func mix(with other: Color, by fraction: Double) -> Color { self }
    public static let red = Color(), green = Color(), orange = Color(), primary = Color(), secondary = Color(), accentColor = Color()
}
extension ShapeStyle where Self == HierarchicalShapeStyle {
    public static var quaternary: HierarchicalShapeStyle { .init() }
    public static var secondary: HierarchicalShapeStyle { .secondary }
    public static var primary: HierarchicalShapeStyle { .primary }
}
extension ShapeStyle where Self == Color {
    public static var white: Color { .white }
    public static var green: Color { .green }
    public static var red: Color { Color.red }
    public static var orange: Color { Color.orange }
}

public struct KeyboardShortcut: Sendable { public static let defaultAction = KeyboardShortcut(), cancelAction = KeyboardShortcut() }
public struct KeyEquivalent: Sendable, ExpressibleByExtendedGraphemeClusterLiteral {
    public init(extendedGraphemeClusterLiteral value: Character) {}
}
public struct EventModifiers: OptionSet, Sendable {
    public let rawValue: Int
    public init(rawValue: Int) { self.rawValue = rawValue }
    public static let command = Self(rawValue: 1), option = Self(rawValue: 2), shift = Self(rawValue: 4)
}
public enum Visibility: Sendable { case automatic, visible, hidden }
public enum ControlSize: Sendable { case mini, small, regular, large }
public protocol ToggleStyle {}
public struct CheckboxToggleStyle: ToggleStyle { public init() {} }
extension ToggleStyle where Self == CheckboxToggleStyle { public static var checkbox: CheckboxToggleStyle { .init() } }
public protocol PickerStyle {}
public protocol MenuStyle {}
public struct ButtonMenuStyle: MenuStyle { public init() {} }
extension MenuStyle where Self == ButtonMenuStyle { public static var button: ButtonMenuStyle { ButtonMenuStyle() } }
public struct MenuPickerStyle: PickerStyle { public init() {} }
extension PickerStyle where Self == MenuPickerStyle { public static var menu: MenuPickerStyle { .init() } }
public protocol PrimitiveButtonStyle {}
public struct PlainButtonStyle: PrimitiveButtonStyle { public init() {} }
extension PrimitiveButtonStyle where Self == PlainButtonStyle { public static var plain: PlainButtonStyle { .init() } }
public struct BorderlessButtonStyle: PrimitiveButtonStyle { public init() {} }
public struct BorderedButtonStyle: PrimitiveButtonStyle { public init() {} }
extension PrimitiveButtonStyle where Self == BorderedButtonStyle { public static var bordered: BorderedButtonStyle { .init() } }
public struct BorderedProminentButtonStyle: PrimitiveButtonStyle { public init() {} }
extension PrimitiveButtonStyle where Self == BorderedProminentButtonStyle { public static var borderedProminent: BorderedProminentButtonStyle { .init() } }
extension PrimitiveButtonStyle where Self == BorderlessButtonStyle { public static var borderless: BorderlessButtonStyle { .init() } }
public struct SubmitTriggers: OptionSet, Sendable {
    public let rawValue: Int
    public init(rawValue: Int) { self.rawValue = rawValue }
    public static let text = Self(rawValue: 1)
}
public struct Edge: Sendable {
    public struct Set: OptionSet, Sendable {
        public let rawValue: Int
        public init(rawValue: Int) { self.rawValue = rawValue }
        public static let leading = Set(rawValue: 2)
        public static let vertical = Set(rawValue: 5), horizontal = Set(rawValue: 10), all = Set(rawValue: 15)
    }
}
public struct TextSelectability: Sendable { public static let enabled = TextSelectability() }
public struct FormStyleConfiguration: Sendable { public static let grouped = FormStyleConfiguration() }
public struct AccessibilityChildBehavior: Sendable { public static let ignore = AccessibilityChildBehavior(), contain = AccessibilityChildBehavior(), combine = AccessibilityChildBehavior() }
public protocol SymbolEffect: Sendable {}
public protocol IndefiniteSymbolEffect {}
public struct RotateSymbolEffect: SymbolEffect, IndefiniteSymbolEffect { public init() {} }
extension SymbolEffect where Self == RotateSymbolEffect { public static var rotate: RotateSymbolEffect { .init() } }
public struct SymbolEffectOptions: Sendable { public static let `default` = SymbolEffectOptions() }
public struct MenuBarExtraStyle: Sendable { public static let window = MenuBarExtraStyle(), menu = MenuBarExtraStyle() }

extension View {
    public func sheet<Content: View>(isPresented: Binding<Bool>, @ViewBuilder content: () -> Content) -> StubView { StubView() }
    public func sheet<Item: Identifiable, Content: View>(item: Binding<Item?>, @ViewBuilder content: @escaping (Item) -> Content) -> StubView { StubView() }
    public func overlay<V: View>(_ overlay: V, alignment: Alignment = .center) -> StubView { StubView() }
    public func shadow(color: Color, radius: CGFloat, x: CGFloat = 0, y: CGFloat = 0) -> StubView { StubView() }
    public func offset(x: CGFloat = 0, y: CGFloat = 0) -> StubView { StubView() }
    public func searchable(text: Binding<String>, prompt: String) -> StubView { StubView() }
    public func textFieldStyle(_ style: TextFieldStyle) -> StubView { StubView() }
    public func font(_ font: Font?) -> StubView { StubView() }
    public func foregroundStyle<S: ShapeStyle>(_ style: S) -> StubView { StubView() }
    public func padding() -> StubView { StubView() }
    public func padding(_ length: CGFloat) -> StubView { StubView() }
    public func padding(_ edges: Edge.Set, _ length: CGFloat? = nil) -> StubView { StubView() }
    public func frame(width: CGFloat? = nil, height: CGFloat? = nil, alignment: Alignment = .center) -> StubView { StubView() }
    public func frame(minWidth: CGFloat? = nil, idealWidth: CGFloat? = nil, maxWidth: CGFloat? = nil, minHeight: CGFloat? = nil,
                      idealHeight: CGFloat? = nil, maxHeight: CGFloat? = nil, alignment: Alignment = .center) -> StubView { StubView() }
    public func disabled(_ disabled: Bool) -> StubView { StubView() }
    public func layoutPriority(_ value: Double) -> StubView { StubView() }
    public func onAppear(perform action: (() -> Void)? = nil) -> StubView { StubView() }
    public func onDisappear(perform action: (() -> Void)? = nil) -> StubView { StubView() }
    public func fixedSize(horizontal: Bool, vertical: Bool) -> StubView { StubView() }
    public func fixedSize() -> StubView { StubView() }
    public func onChange<V: Equatable>(of value: V, initial: Bool = false, _ action: @escaping (V, V) -> Void) -> StubView { StubView() }
    public func task(priority: TaskPriority = .userInitiated, _ action: @escaping @MainActor @Sendable () async -> Void) -> StubView { StubView() }
    public func task<T: Equatable>(id value: T, priority: TaskPriority = .userInitiated, _ action: @escaping @MainActor @Sendable () async -> Void) -> StubView { StubView() }
    public func onReceive<P: StubPublisher>(_ publisher: P, perform action: @escaping (P.Output) -> Void) -> StubView { StubView() }
    public func keyboardShortcut(_ shortcut: KeyboardShortcut) -> StubView { StubView() }
    public func help<S: StringProtocol>(_ text: S) -> StubView { StubView() }
    public func textSelection(_ selectability: TextSelectability) -> StubView { StubView() }
    public func accessibilityIdentifier(_ identifier: String) -> StubView { StubView() }
    public func accessibilityElement(children: AccessibilityChildBehavior = .ignore) -> StubView { StubView() }
    public func formStyle(_ style: FormStyleConfiguration) -> StubView { StubView() }
    public func tag<V: Hashable>(_ tag: V) -> StubView { StubView() }
    public func accessibilityLabel<S: StringProtocol>(_ label: S) -> StubView { StubView() }
    public func accessibilityValue<S: StringProtocol>(_ value: S) -> StubView { StubView() }
    public func accessibilityHint<S: StringProtocol>(_ hint: S) -> StubView { StubView() }
    public func accessibilityHidden(_ hidden: Bool) -> StubView { StubView() }
    public func contextMenu<M: View>(@ViewBuilder menuItems: () -> M) -> StubView { StubView() }
    public func menuIndicator(_ visibility: Visibility) -> StubView { StubView() }
    public func symbolEffect<T: IndefiniteSymbolEffect & SymbolEffect>(_ effect: T, options: SymbolEffectOptions = .default, isActive: Bool = true) -> StubView { StubView() }
    public func background<S: ShapeStyle>(_ style: S, in shape: RoundedRectangle) -> StubView { StubView() }
    public func background<V: View>(alignment: Alignment = .center, @ViewBuilder content: () -> V) -> StubView { StubView() }
    public func focusable(_ isFocusable: Bool = true) -> StubView { StubView() }
    public func allowsHitTesting(_ enabled: Bool) -> StubView { StubView() }
    public func opacity(_ opacity: Double) -> StubView { StubView() }
    public func accessibilityActions<Content: View>(@ViewBuilder _ content: () -> Content) -> StubView { StubView() }
    public func labelsHidden() -> StubView { StubView() }
    public func toggleStyle<S: ToggleStyle>(_ style: S) -> StubView { StubView() }
    public func pickerStyle<S: PickerStyle>(_ style: S) -> StubView { StubView() }
    public func menuStyle<S: MenuStyle>(_ style: S) -> StubView { StubView() }
    public func tint(_ tint: Color?) -> StubView { StubView() }
    public func buttonStyle<S: PrimitiveButtonStyle>(_ style: S) -> StubView { StubView() }
    public func controlSize(_ size: ControlSize) -> StubView { StubView() }
    public func keyboardShortcut(_ key: KeyEquivalent, modifiers: EventModifiers = .command) -> StubView { StubView() }
    public func lineLimit(_ number: Int?) -> StubView { StubView() }
    public func focusSection() -> StubView { StubView() }
    public func truncationMode(_ mode: Text.TruncationMode) -> StubView { StubView() }
    public func onExitCommand(perform action: (() -> Void)?) -> StubView { StubView() }
    public func onSubmit(of triggers: SubmitTriggers = .text, _ action: @escaping () -> Void) -> StubView { StubView() }
    public func focused(_ condition: FocusState<Bool>.Binding) -> StubView { StubView() }
    public func confirmationDialog<S: StringProtocol, A: View, M: View>(_ title: S, isPresented: Binding<Bool>, titleVisibility: Visibility = .automatic,
                                                                     @ViewBuilder actions: () -> A, @ViewBuilder message: () -> M) -> StubView { StubView() }
    public func confirmationDialog<S: StringProtocol, A: View, M: View, T>(_ title: S, isPresented: Binding<Bool>, titleVisibility: Visibility = .automatic,
                                                                        presenting data: T?, @ViewBuilder actions: (T) -> A,
                                                                        @ViewBuilder message: (T) -> M) -> StubView { StubView() }
    public func alert<S: StringProtocol, A: View, M: View>(_ title: S, isPresented: Binding<Bool>,
                                                         @ViewBuilder actions: () -> A, @ViewBuilder message: () -> M) -> StubView { StubView() }
}

@MainActor public protocol ViewModifier {
    associatedtype Body: View
    typealias Content = StubView
    @ViewBuilder func body(content: Content) -> Body
}
extension View {
    public func modifier<M: ViewModifier>(_ modifier: M) -> StubView { StubView() }
}

// MARK: Combine-ish publisher for onReceive

public protocol StubPublisher { associatedtype Output }
public struct NotificationPublisher: StubPublisher { public typealias Output = Notification }
extension NotificationCenter {
    public func publisher(for name: Notification.Name, object: AnyObject? = nil) -> NotificationPublisher { NotificationPublisher() }
}

// MARK: state

@propertyWrapper public struct State<Value> {
    public init(wrappedValue value: Value) {}
    public init(initialValue value: Value) {}
    public var wrappedValue: Value { get { stub() } nonmutating set { stub() } }
    public var projectedValue: Binding<Value> { stub() }
}
// In a constrained extension, as in SwiftUI: declared in the type, the compiler picks it as the default
// initializer for a non-optional `@State var x: T` set in init (`_x = State(initialValue:)`) and fails.
extension State where Value: ExpressibleByNilLiteral { public init() {} }

@propertyWrapper public struct FocusState<Value: Hashable> {
    @propertyWrapper public struct Binding {
        public init(wrappedValue: Value) { stub() }
        public var wrappedValue: Value { get { stub() } nonmutating set { stub() } }
        public var projectedValue: Binding { self }
    }
    public init() where Value == Bool {}
    public var wrappedValue: Value { get { stub() } nonmutating set { stub() } }
    public var projectedValue: Binding { stub() }
}

@propertyWrapper @dynamicMemberLookup public struct Binding<Value> {
    public init(get: @escaping () -> Value, set: @escaping (Value) -> Void) {}
    public var wrappedValue: Value { get { stub() } nonmutating set { stub() } }
    public var projectedValue: Binding<Value> { self }
    public subscript<T>(dynamicMember keyPath: WritableKeyPath<Value, T>) -> Binding<T> { stub() }
}

@propertyWrapper @dynamicMemberLookup public struct Bindable<Value: AnyObject> {
    public init(wrappedValue: Value) {}
    public init(_ wrappedValue: Value) {}
    public var wrappedValue: Value { stub() }
    public var projectedValue: Bindable<Value> { self }
    public subscript<T>(dynamicMember keyPath: ReferenceWritableKeyPath<Value, T>) -> Binding<T> { stub() }
}

public struct EnvironmentValues {
    public var openWindow: OpenWindowAction { stub() }
    public var dismissWindow: DismissWindowAction { stub() }
    public var openSettings: OpenSettingsAction { stub() }
    public var dismiss: DismissAction { stub() }
    public var colorSchemeContrast: ColorSchemeContrast { stub() }
    public var accessibilityReduceMotion: Bool { stub() }
}
@MainActor public struct DismissAction { public func callAsFunction() { stub() } }
public enum ColorSchemeContrast: Sendable, Hashable { case standard, increased }
@MainActor public struct OpenWindowAction { public func callAsFunction(id: String) { stub() } }
@MainActor public struct DismissWindowAction { public func callAsFunction(id: String) { stub() } }
@MainActor public struct OpenSettingsAction { public func callAsFunction() { stub() } }

@propertyWrapper public struct Environment<Value> {
    public init(_ keyPath: KeyPath<EnvironmentValues, Value>) {}
    public var wrappedValue: Value { stub() }
}

// MARK: hosting

@MainActor open class NSHostingView<Content: View>: NSView {
    public init(rootView: Content) { stub() }
    open var sizingOptions: NSHostingSizingOptions { get { stub() } set { stub() } }
}

public struct NSHostingSizingOptions: OptionSet, Sendable {
    public let rawValue: UInt
    public init(rawValue: UInt) { self.rawValue = rawValue }
    public static let minSize = Self(rawValue: 1 << 0)
    public static let intrinsicContentSize = Self(rawValue: 1 << 1)
    public static let maxSize = Self(rawValue: 1 << 2)
    public static let preferredContentSize = Self(rawValue: 1 << 3)
    public static let standardBounds: Self = [.minSize, .intrinsicContentSize, .maxSize]
}

// MARK: scenes and apps

@MainActor public protocol Scene {
    associatedtype Body: Scene
    @SceneBuilder var body: Body { get }
}
public struct StubScene: Scene { nonisolated public init() {}; public var body: Never { return stub() } }
extension Never: Scene {}

@resultBuilder public enum SceneBuilder {
    public static func buildBlock<each C: Scene>(_ content: repeat each C) -> StubScene { StubScene() }
}

public struct MenuBarExtra<Content: View, Label: View>: Scene {
    public init(@ViewBuilder content: () -> Content, @ViewBuilder label: () -> Label) {}
    public init(isInserted: Binding<Bool>, @ViewBuilder content: () -> Content, @ViewBuilder label: () -> Label) {}
    public var body: Never { return stub() }
}
public struct Window<Content: View>: Scene {
    public init<S: StringProtocol>(_ title: S, id: String, @ViewBuilder content: () -> Content) {}
    public var body: Never { return stub() }
}
public struct Settings<Content: View>: Scene {
    public init(@ViewBuilder content: () -> Content) {}
    public var body: Never { return stub() }
}
public struct WindowResizability: Sendable { public static let contentMinSize = WindowResizability(), contentSize = WindowResizability(), automatic = WindowResizability() }
extension Scene {
    public func menuBarExtraStyle(_ style: MenuBarExtraStyle) -> StubScene { StubScene() }
    public func windowResizability(_ resizability: WindowResizability) -> StubScene { StubScene() }
}

@MainActor public protocol App {
    associatedtype Body: Scene
    @SceneBuilder var body: Body { get }
    init()
}
extension App {
    public static func main() { stub() }
}

@MainActor @propertyWrapper public struct NSApplicationDelegateAdaptor<DelegateType: NSObject & NSApplicationDelegate> {
    public init(_ delegateType: DelegateType.Type = DelegateType.self) {}
    public var wrappedValue: DelegateType { stub() }
}
