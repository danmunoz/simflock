import SwiftUI

/// The one screen: a count and a button that raises it. The UI tests tap the button and read
/// the count by their accessibility identifiers.
struct CounterView: View {
    @State private var count: Int

    init(count: Int = 0) {
        _count = State(initialValue: count)
    }

    var body: some View {
        VStack(spacing: 24) {
            Text("Count: \(count)")
                .font(.largeTitle)
                .monospacedDigit()
                .accessibilityIdentifier("count")
            Button("Add one") {
                count += 1
            }
            .buttonStyle(.borderedProminent)
            .accessibilityIdentifier("add")
        }
        .padding()
    }
}

#if DEBUG
#Preview("Start") {
    CounterView()
}

#Preview("After taps") {
    CounterView(count: 42)
}
#endif
