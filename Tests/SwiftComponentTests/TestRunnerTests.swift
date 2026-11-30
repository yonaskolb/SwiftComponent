import Foundation
import SwiftUI
import XCTest
@testable import SwiftComponent

@available(iOS 16, macOS 13, tvOS 16, watchOS 9, *)
@MainActor
final class TestRunnerTests: XCTestCase {

    func testSyncOutputLandsInItsStep() async {
        let test = Test<ParentComponent>("Sync output") {
            Step.action(.emit)
                .expectOutput(.done)
        }

        let result = await ParentComponent.run(test)
        XCTAssertEqual(result.steps.flatMap(\.allErrors), [])
    }

    func testChildOutputReachesParentInItsStep() async {
        let test = Test<ParentComponent>("Child output") {
            Step.connection(\.child) {
                Step.action(.finish)
                    .expectOutput(.finished)
            }
            .expectTask("one")
            .expectTask("two")
            .expectTask("three")
            .expectState(\.handledChild, true)
        }

        let result = await ParentComponent.run(test)
        XCTAssertEqual(result.steps.flatMap(\.allErrors), [])
    }

    func testBindingOutputLandsInItsStep() async {
        let test = Test<ParentComponent>("Binding output") {
            Step.binding(\.name, "changed")
                .expectOutput(.done)
        }

        let result = await ParentComponent.run(test)
        XCTAssertEqual(result.steps.flatMap(\.allErrors), [])
    }

    func testDisappearIsAwaited() async {
        let test = Test<ParentComponent>("Disappear") {
            Step.appear()
            Step.disappear()
                .expectState(\.disappeared, true)
        }

        let result = await ParentComponent.run(test)
        XCTAssertEqual(result.steps.flatMap(\.allErrors), [])
        let disappeared = result.steps.last?.events.contains { event in
            if case .view(.disappear) = event.type { return true }
            return false
        }
        XCTAssertEqual(disappeared, true)
    }

    func testStuckTaskFailsTheStep() async {
        let test = Test<ParentComponent>("Stuck") {
            Step.action(.hang)
        }

        let model = ViewModel<ParentModel>(state: .init())
        let result = await ParentComponent.runTest(test, model: model, assertions: [], pendingTaskTimeout: 0.1)
        model.store.cancelTasks()
        XCTAssertEqual(result.steps.last?.stepErrors.map(\.error), ["Tasks in Parent were still running 0.1s after the step"])
    }

    func testStuckTaskInNestedStepFailsTheStep() async {
        let test = Test<ParentComponent>("Nested stuck") {
            Step.connection(\.child) {
                Step.action(.hang)
            }
        }

        let model = ViewModel<ParentModel>(state: .init())
        let result = await ParentComponent.runTest(test, model: model, assertions: [], pendingTaskTimeout: 0.1)
        model.connectedModel(\.child).store.cancelTasks()
        XCTAssertEqual(result.steps.last?.children.last?.stepErrors.map(\.error), ["Tasks in Child were still running 0.1s after the step"])
    }

    func testCancelledRunReportsNoPendingTasks() async {
        let test = Test<ParentComponent>("Cancelled") {
            Step.action(.hang)
        }

        let model = ViewModel<ParentModel>(state: .init())
        let run = Task { await ParentComponent.runTest(test, model: model, assertions: [], pendingTaskTimeout: 5) }
        try? await Task.sleep(nanoseconds: 50_000_000)
        run.cancel()
        let result = await run.value
        model.store.cancelTasks()
        XCTAssertEqual(result.steps.last?.stepErrors.map(\.error), [])
    }

    func testChainedTasksSettleUnderPlaybackDelay() async {
        let test = Test<ParentComponent>("Playback delay") {
            Step.connection(\.child) {
                Step.action(.finish)
                    .expectOutput(.finished)
            }
            .expectState(\.handledChild, true)
        }

        let model = ViewModel<ParentModel>(state: .init())
        let result = await ParentComponent.runTest(test, model: model, assertions: [], delay: 0.4)
        XCTAssertEqual(result.steps.flatMap(\.allErrors), [])
    }

    func testNonAwaitedAppearIsNotWaitedOn() async {
        let test = Test<ListeningComponent>("Non-awaited appear") {
            Step.appear(await: false)
            Step.action(.tap)
                .expectState(\.tapped, true)
            Step.disappear()
        }

        let result = await ListeningComponent.run(test)
        XCTAssertEqual(result.steps.flatMap(\.allErrors), [])
    }
}

/// Its appear() keeps running until it's cancelled, like a screen that listens to a stream.
@ComponentModel
private struct ListeningModel {

    struct State: Equatable {
        var tapped = false
    }

    enum Action {
        case tap
    }

    func appear() async {
        while !_Concurrency.Task.isCancelled {
            try? await _Concurrency.Task.sleep(nanoseconds: 10_000_000)
        }
    }

    func handle(action: Action) async {
        state.tapped = true
    }
}

private struct ListeningComponent: Component {
    typealias Model = ListeningModel

    static func view(model: ViewModel<ListeningModel>) -> some View {
        EmptyView()
    }

    static var preview = Snapshot(state: .init())
    static var tests: Tests {}
}

@ComponentModel
private struct ParentModel {

    struct Connections {
        let child = Connection<ChildModel>(output: Input.child)
            .connect(state: \.child)
    }

    struct State: Equatable {
        var name = ""
        var child = ChildModel.State()
        var handledChild = false
        var disappeared = false
    }

    enum Action {
        case emit
        case hang
    }

    enum Output {
        case done
    }

    enum Input {
        case child(ChildModel.Output)
    }

    func handle(action: Action) async {
        switch action {
        case .emit:
            output(.done)
        case .hang:
            store.addTask {
                while !_Concurrency.Task.isCancelled {
                    await _Concurrency.Task.yield()
                }
            }
        }
    }

    func handle(input: Input) async {
        switch input {
        case .child(.finished):
            await task("one") {}
            await task("two") {}
            await task("three") {}
            state.handledChild = true
        }
    }

    func binding(keyPath: PartialKeyPath<State>) async {
        output(.done)
    }

    func disappear() async {
        state.disappeared = true
    }
}

@ComponentModel
private struct ChildModel {

    struct State: Equatable {}

    enum Action {
        case finish
        case hang
    }

    enum Output {
        case finished
    }

    func handle(action: Action) async {
        switch action {
        case .finish:
            output(.finished)
        case .hang:
            store.addTask {
                while !_Concurrency.Task.isCancelled {
                    await _Concurrency.Task.yield()
                }
            }
        }
    }
}

private struct ParentComponent: Component {
    typealias Model = ParentModel

    static func view(model: ViewModel<ParentModel>) -> some View {
        EmptyView()
    }

    static var preview = Snapshot(state: .init())
    static var tests: Tests {}
}
