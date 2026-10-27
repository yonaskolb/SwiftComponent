import SwiftUI
import XCTest
@testable import SwiftComponent

@MainActor private var gate = Gate()

@available(iOS 16, macOS 13, tvOS 16, watchOS 9, *)
@MainActor
final class PresentationLifecycleTests: XCTestCase {

    override func setUp() async throws {
        gate = Gate()
    }

    func test_dismissedOptionalChild_staysDismissed() async {
        let parent = ViewModel<Parent>(state: .init())

        parent.state.optional = .init()
        let sheet = Sheet(parent.presentations.optional)
        await gate.arrivals(1)
        sheet.dismiss()
        gate.open()
        await sheet.appear.value

        XCTAssertNil(parent.state.optional)
    }

    func test_dismissedCaseChild_staysDismissed() async {
        let parent = ViewModel<Parent>(state: .init())

        parent.state.destination = .child(.init())
        let sheet = Sheet(parent.presentations.destination)
        await gate.arrivals(1)
        sheet.dismiss()
        gate.open()
        await sheet.appear.value

        XCTAssertNil(parent.state.destination)
    }

    func test_reopenedChild_onlyGetsItsOwnWrites() async {
        let parent = ViewModel<Parent>(state: .init())

        parent.state.destination = .child(.init())
        let first = Sheet(parent.presentations.destination)
        await gate.arrivals(1)
        first.dismiss()
        parent.state.destination = .child(.init())
        let second = Sheet(parent.presentations.destination)
        await gate.arrivals(2)
        gate.open()
        await first.appear.value
        await second.appear.value

        XCTAssertFalse(first.model.store === second.model.store)
        XCTAssertEqual(first.model.state.messages, ["nudge"])
        XCTAssertEqual(parent.state.destination?[case: \.child]?.messages, ["nudge"])
    }

    func test_reopenedChild_isTheOnlyChildModel() async {
        let parent = ViewModel<Parent>(state: .init())

        parent.state.destination = .child(.init())
        let first = Sheet(parent.presentations.destination)
        await gate.arrivals(1)
        first.dismiss()
        parent.state.destination = .child(.init())
        let second = Sheet(parent.presentations.destination)
        await gate.arrivals(2)
        var children: [ComponentStore<Child>] = []
        await parent.store.model.childModel(Child.self) { children.append($0.store) }
        gate.open()
        await first.appear.value
        await second.appear.value

        XCTAssertEqual(children.map(\.id), [second.model.store.id])
    }

    func test_reopenedChild_keepsOnlyItsOwnRoute() async {
        let parent = ViewModel<Parent>(state: .init())

        parent.state.destination = .child(.init())
        let first = Sheet(parent.presentations.destination)
        first.model.store.route = .info
        await gate.arrivals(1)
        first.dismiss()
        parent.state.destination = .child(.init())
        let second = Sheet(parent.presentations.destination)
        let restoredRoute = second.model.store.route
        second.model.store.route = .info
        // What the first sheet's view model does when it goes away.
        parent.store.graph.remove(first.model)
        await gate.arrivals(2)
        gate.open()
        await first.appear.value
        await second.appear.value

        XCTAssertNil(restoredRoute)
        XCTAssertEqual(parent.store.graph.getRoute(store: second.model.store), .info)
    }

    func test_dismissedChild_stillSendsOutput() async {
        let parent = ViewModel<Parent>(state: .init())

        parent.state.destination = .child(.init())
        let sheet = Sheet(parent.presentations.destination)
        let action = Task { await sheet.model.sendAsync(.presentNext) }
        await gate.arrivals(2)
        sheet.dismiss()
        gate.open()
        await action.value
        await sheet.appear.value

        XCTAssertTrue(parent.state.presentedNext)
    }

    func test_childDismissedByAncestor_staysDismissed() async {
        let root = ViewModel<Root>(state: .init())
        let parent = root.connectedModel(\.parent)

        parent.state.optional = .init()
        let sheet = Sheet(parent.presentations.optional)
        await gate.arrivals(1)
        root.state.parent = .init()
        sheet.close()
        gate.open()
        await sheet.appear.value

        XCTAssertNil(root.state.parent.optional)
    }

    func test_childDismissedByAncestor_isNotReusedWhenReopened() async {
        let root = ViewModel<Root>(state: .init())
        let parent = root.connectedModel(\.parent)

        parent.state.destination = .child(.init())
        let first = Sheet(parent.presentations.destination)
        await gate.arrivals(1)
        root.state.parent = .init()
        first.close()
        parent.state.destination = .child(.init())
        let second = Sheet(parent.presentations.destination)
        await gate.arrivals(2)
        gate.open()
        await first.appear.value
        await second.appear.value

        XCTAssertFalse(first.model.store === second.model.store)
        XCTAssertEqual(root.state.parent.destination?[case: \.child]?.messages, ["nudge"])
    }
}

/// Drives a presented child the way `.sheet(item:)` and `ComponentView` do.
@MainActor
private struct Sheet<Model: ComponentModel> {
    let binding: Binding<ViewModel<Model>?>
    let model: ViewModel<Model>
    let appear: Task<Void, Never>

    init(_ binding: Binding<ViewModel<Model>?>) {
        self.binding = binding
        let model = binding.wrappedValue!
        self.model = model
        appear = Task { await model.appearAsync(first: true) }
    }

    func dismiss() {
        binding.wrappedValue = nil
        close()
    }

    /// What the view does when the sheet goes away without its binding being set.
    func close() {
        appear.cancel()
        model.disappear()
    }
}

/// Holds work at `pass()` until the test opens it, standing in for a slow request.
@MainActor
private final class Gate {
    private var held: [CheckedContinuation<Void, Never>] = []
    private var watchers: [(count: Int, continuation: CheckedContinuation<Void, Never>)] = []

    func pass() async {
        await withCheckedContinuation { continuation in
            held.append(continuation)
            let ready = watchers.filter { $0.count <= held.count }
            watchers.removeAll { $0.count <= held.count }
            ready.forEach { $0.continuation.resume() }
        }
    }

    /// Returns once `count` callers are held.
    func arrivals(_ count: Int) async {
        guard held.count < count else { return }
        await withCheckedContinuation { watchers.append((count, $0)) }
    }

    func open() {
        held.forEach { $0.resume() }
        held = []
    }
}

@ComponentModel
private struct Root {

    struct Connections {
        let parent = Connection<Parent>(output: .ignore).connect(state: \.parent)
    }

    struct State {
        var parent = Parent.State()
    }
}

@ComponentModel
private struct Parent {

    struct Connections {
        let optional = Connection<Child>(output: .ignore).connect(state: \.optional)
        let destination = Connection<Child> { $0.model.state.presentedNext = true }
            .connect(state: \.destination, case: \.child)
    }

    struct State {
        var optional: Child.State?
        var destination: Destination?
        var presentedNext = false
    }

    @CasePathable
    enum Destination {
        case child(Child.State)
    }
}

@ComponentModel
private struct Child {

    struct State {
        var messages: [String] = []
    }

    enum Action {
        case presentNext
    }

    enum Output {
        case presentNext
    }

    enum Route {
        case info
    }

    func connect(route: Route) -> RouteConnection {
        RouteConnection()
    }

    func appear() async {
        let message = await task("load") {
            await gate.pass()
            return "nudge"
        }
        state.messages.append(message)
    }

    func handle(action: Action) async {
        switch action {
        case .presentNext:
            dismiss()
            await gate.pass()
            output(.presentNext)
        }
    }
}
