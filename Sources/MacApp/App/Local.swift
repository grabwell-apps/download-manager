import SwiftUI

/// View-local state, equivalent to `@State`.
///
/// In current SDKs `@State` expands through a SwiftUI macro whose plugin ships only with full Xcode,
/// so it fails to build with the Command Line Tools alone. Holding `State` as a stored value inside a
/// `DynamicProperty` gives SwiftUI the same managed storage without the macro.
@propertyWrapper
struct Local<Value>: DynamicProperty {
    private var storage: State<Value>

    init(wrappedValue: Value) {
        storage = State(initialValue: wrappedValue)
    }

    var wrappedValue: Value {
        get { storage.wrappedValue }
        nonmutating set { storage.wrappedValue = newValue }
    }

    var projectedValue: Binding<Value> { storage.projectedValue }
}
