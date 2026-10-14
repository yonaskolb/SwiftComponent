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
        XCTAssertEqual(result.steps.last?.stepErrors.map(\.error), ["Tasks were still running 0.1s after the step"])
    }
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
    }

    enum Output {
        case finished
    }

    func handle(action: Action) async {
        switch action {
        case .finish:
            output(.finished)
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
