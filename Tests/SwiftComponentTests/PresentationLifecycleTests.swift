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

    // MARK: Lookups

    func test_presentedChild_reachesItsParent() async {
        let parent = ViewModel<Parent>(state: .init())

        parent.state.destination = .child(.init())
        let sheet = Sheet(parent.presentations.destination)
        await gate.arrivals(1)
        gate.open()
        await sheet.appear.value

        XCTAssertEqual(parent.state.loads, 1)
    }

    func test_dismissedChild_cannotReachItsParent() async {
        let parent = ViewModel<Parent>(state: .init())

        parent.state.destination = .child(.init())
        let sheet = Sheet(parent.presentations.destination)
        await gate.arrivals(1)
        sheet.dismiss()
        gate.open()
        await sheet.appear.value

        XCTAssertEqual(sheet.model.state.messages, ["nudge"])
        XCTAssertEqual(parent.state.loads, 0)
    }

    func test_dismissedChild_findsNoOtherModels() async {
        let parent = ViewModel<Parent>(state: .init())

        parent.state.destination = .child(.init())
        let sheet = Sheet(parent.presentations.destination)
        let child = sheet.model.store.model!
        var whilePresented = 0
        var afterDismissal = 0
        await child.otherModel(Parent.self) { _ in whilePresented += 1 }
        await gate.arrivals(1)
        sheet.dismiss()
        await child.otherModel(Parent.self) { _ in afterDismissal += 1 }
        gate.open()
        await sheet.appear.value

        XCTAssertEqual(whilePresented, 1)
        XCTAssertEqual(afterDismissal, 0)
    }

    func test_lookup_skipsAModelDismissedByAnEarlierClosure() async {
        let parent = ViewModel<Parent>(state: .init())

        parent.state.optional = .init()
        parent.state.destination = .child(.init())
        let first = Sheet(parent.presentations.optional)
        let second = Sheet(parent.presentations.destination)
        await gate.arrivals(2)
        var children: [ComponentStore<Child>] = []
        await parent.store.model.childModel(Child.self) {
            children.append($0.store)
            // Dismisses whichever child the lookup hasn't reached yet.
            if $0.store === first.model.store {
                parent.state.destination = nil
            } else {
                parent.state.optional = nil
            }
        }
        first.close()
        second.close()
        gate.open()
        await first.appear.value
        await second.appear.value

        XCTAssertEqual(children.count, 1)
    }

    // MARK: Routes

    private func routeSheet(_ parent: ViewModel<Parent>) -> Sheet<Child> {
        Sheet(parent.store.model.route(to: Parent.Route.child, state: .init()), presentedBy: parent)
    }

    func test_reopenedRoute_isTheOnlyChildModel() async {
        let parent = ViewModel<Parent>(state: .init())

        let first = routeSheet(parent)
        await gate.arrivals(1)
        first.dismiss()
        let second = routeSheet(parent)
        await gate.arrivals(2)
        var children: [ComponentStore<Child>] = []
        await parent.store.model.childModel(Child.self) { children.append($0.store) }
        gate.open()
        await first.appear.value
        await second.appear.value

        XCTAssertTrue(first.model.store.isDetached)
        XCTAssertEqual(children.map(\.id), [second.model.store.id])
        XCTAssertEqual(second.model.state.messages, ["nudge"])
        XCTAssertEqual(parent.state.loads, 1)
    }

    func test_reopenedRoute_keepsOnlyItsOwnRoute() async {
        let parent = ViewModel<Parent>(state: .init())

        let first = routeSheet(parent)
        first.model.store.route = .info
        await gate.arrivals(1)
        first.dismiss()
        let second = routeSheet(parent)
        let restoredRoute = second.model.store.route
        second.model.store.route = .info
        // What the first route's view model does when it goes away.
        parent.store.graph.remove(first.model)
        await gate.arrivals(2)
        gate.open()
        await first.appear.value
        await second.appear.value

        XCTAssertNil(restoredRoute)
        XCTAssertEqual(parent.store.graph.getRoute(store: second.model.store), .info)
    }

    func test_replacedRoute_detachesTheOldChild() async {
        let parent = ViewModel<Parent>(state: .init())

        let first = routeSheet(parent)
        first.model.store.route = .info
        await gate.arrivals(1)
        let second = routeSheet(parent)
        first.close()
        await gate.arrivals(2)
        gate.open()
        await first.appear.value
        await second.appear.value

        XCTAssertTrue(first.model.store.isDetached)
        XCTAssertFalse(second.model.store.isDetached)
        XCTAssertNil(second.model.store.route)
    }

    func test_dismissRoute_detachesTheChild() async {
        let parent = ViewModel<Parent>(state: .init())

        let sheet = routeSheet(parent)
        await gate.arrivals(1)
        parent.store.model.dismissRoute()
        // dismissRoute clears the route on the next main queue turn.
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
        sheet.close()
        gate.open()
        await sheet.appear.value

        XCTAssertNil(parent.store.route)
        XCTAssertTrue(sheet.model.store.isDetached)
    }

    func test_dismissedRouteChild_stillSendsOutput() async {
        let parent = ViewModel<Parent>(state: .init())

        let sheet = routeSheet(parent)
        let action = Task { await sheet.model.sendAsync(.presentNext) }
        await gate.arrivals(2)
        sheet.dismiss()
        gate.open()
        await action.value
        await sheet.appear.value

        XCTAssertTrue(sheet.model.store.isDetached)
        XCTAssertTrue(parent.state.presentedNext)
    }

    // MARK: Test branches

    func test_routeDismissedInABranch_comesBackAttached() async {
        let parent = ViewModel<Parent>(state: .init())
        var child: ViewModel<Child>?
        let test = Test<ParentComponent>("Branch") {
            Step.run("Present") {
                child = parent.store.model.route(to: Parent.Route.child, state: .init()).model
            }
            Step.branch("Dismiss") {
                Step.run("Dismiss") { parent.route = nil }
            }
        }

        let result = await ParentComponent.runTest(test, model: parent, assertions: [])
        var children: [ComponentStore<Child>] = []
        await parent.store.model.childModel(Child.self) { children.append($0.store) }
        let wasDetached = child?.store.isDetached
        parent.route = nil

        XCTAssertEqual(result.steps.flatMap(\.allErrors), [])
        XCTAssertEqual(wasDetached, false)
        XCTAssertEqual(children.map(\.id), [child?.store.id])
        // Still the store's route child, so dismissing it for real detaches it.
        XCTAssertEqual(child?.store.isDetached, true)
    }

    func test_routeReplacedInABranch_comesBackAttached() async {
        let parent = ViewModel<Parent>(state: .init())
        var child: ViewModel<Child>?
        var replacement: ViewModel<Child>?
        let test = Test<ParentComponent>("Branch") {
            Step.run("Present") {
                child = parent.store.model.route(to: Parent.Route.child, state: .init()).model
            }
            Step.branch("Replace") {
                Step.run("Replace") {
                    replacement = parent.store.model.route(to: Parent.Route.child, state: .init()).model
                }
            }
        }

        let result = await ParentComponent.runTest(test, model: parent, assertions: [])

        XCTAssertEqual(result.steps.flatMap(\.allErrors), [])
        XCTAssertEqual(child?.store.isDetached, false)
        XCTAssertEqual(replacement?.store.isDetached, true)
    }

    func test_childDismissedInABranch_comesBackAttached() async {
        let parent = ViewModel<Parent>(state: .init())
        var first: ViewModel<Child>?
        let test = Test<ParentComponent>("Branch") {
            Step.run("Present") {
                parent.state.destination = .child(.init())
                first = parent.presentations.destination.wrappedValue
            }
            Step.branch("Dismiss") {
                Step.run("Dismiss") { parent.state.destination = nil }
            }
        }

        let result = await ParentComponent.runTest(test, model: parent, assertions: [])
        let restored = parent.presentations.destination.wrappedValue
        restored?.state.messages = ["restored"]

        XCTAssertEqual(result.steps.flatMap(\.allErrors), [])
        XCTAssertEqual(first?.store.isDetached, true)
        XCTAssertEqual(restored?.store.isDetached, false)
        XCTAssertEqual(parent.state.destination?[case: \.child]?.messages, ["restored"])
    }

    // MARK: Known gap

    // A slot that is replaced without ever being empty keeps its store, so the old child's
    // work lands in the new child's state (ENG-1272). These pin that, so a fix shows up here.

    func test_knownGap_childReplacedInOneWrite_sharesItsStore() async {
        let parent = ViewModel<Parent>(state: .init())

        parent.state.destination = .child(.init())
        let first = Sheet(parent.presentations.destination)
        await gate.arrivals(1)
        parent.state.destination = .child(.init(messages: ["new"]))
        first.close()
        let second = Sheet(parent.presentations.destination)
        await gate.arrivals(2)
        gate.open()
        await first.appear.value
        await second.appear.value

        XCTAssertTrue(first.model.store === second.model.store)
        XCTAssertEqual(parent.state.destination?[case: \.child]?.messages, ["new", "nudge", "nudge"])
    }

    func test_knownGap_childReplacedByAncestorInOneWrite_sharesItsStore() async {
        let root = ViewModel<Root>(state: .init())
        let parent = root.connectedModel(\.parent)

        parent.state.destination = .child(.init())
        let first = Sheet(parent.presentations.destination)
        await gate.arrivals(1)
        root.state.parent = .init(destination: .child(.init(messages: ["new"])))
        first.close()
        let second = Sheet(parent.presentations.destination)
        await gate.arrivals(2)
        gate.open()
        await first.appear.value
        await second.appear.value

        XCTAssertTrue(first.model.store === second.model.store)
        XCTAssertEqual(root.state.parent.destination?[case: \.child]?.messages, ["new", "nudge", "nudge"])
    }
}

/// Drives a presented child the way `.sheet(item:)` and `ComponentView` do.
@MainActor
private struct Sheet<Model: ComponentModel> {
    let model: ViewModel<Model>
    let appear: Task<Void, Never>
    private let clear: () -> Void

    init(_ binding: Binding<ViewModel<Model>?>) {
        self.init(model: binding.wrappedValue!) { binding.wrappedValue = nil }
    }

    /// A child presented by `parent`'s route. `ComponentView` clears the route on a swipe.
    init<Presenter: ComponentModel>(_ route: ComponentRoute<Model>, presentedBy parent: ViewModel<Presenter>) {
        self.init(model: route.model) { parent.store.route = nil }
    }

    private init(model: ViewModel<Model>, clear: @escaping () -> Void) {
        self.model = model
        self.clear = clear
        appear = Task { await model.appearAsync(first: true) }
    }

    func dismiss() {
        clear()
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
        var loads = 0
    }

    @CasePathable
    enum Destination {
        case child(Child.State)
    }

    enum Input {
        case presentNext
    }

    enum Route {
        case child(ComponentRoute<Child>)
    }

    func connect(route: Route) -> RouteConnection {
        switch route {
        case .child(let route):
            connect(route, output: { _ in Input.presentNext })
        }
    }

    func handle(input: Input) async {
        state.presentedNext = true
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
        await parentModel(Parent.self) { $0.state.loads += 1 }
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

private struct ParentComponent: Component {
    typealias Model = Parent

    static func view(model: ViewModel<Parent>) -> some View {
        EmptyView()
    }

    static var preview = Snapshot(state: .init())
    static var tests: Tests {}
}
