import Foundation
import XCTest
@testable import SwiftComponent
import Perception
import CasePaths

/// A child presented through an optional enum case writes through the parent's state. An observer
/// that reads the parent's state while being notified, as SwiftUI does when it updates
/// synchronously, must not hit an exclusivity conflict.
@available(iOS 16, macOS 13, tvOS 16, watchOS 9, *)
@MainActor
final class ExclusivityTests: XCTestCase {

    @ComponentModel
    fileprivate struct Parent {

        struct Connections {
            let child = Connection<Child>(output: .ignore)
                .connect(state: \.destination, case: \.child)
            let keyPathChild = Connection<Child>(output: .ignore)
                .connect(state: \.child)
        }

        struct State {
            var destination: Destination?
            var child: Child.State = .init()
        }

        @CasePathable
        enum Destination: Equatable {
            indirect case child(Child.State)
        }
    }

    @ComponentModel
    fileprivate struct Child {

        struct State: Equatable {
            var value = 0
        }

        enum Action {
            case replace
        }

        func handle(action: Action) async {
            switch action {
            case .replace:
                // A fresh value has a new identity, so the parent's observers are notified.
                mutate(\.self, .init(value: state.value + 1))
            }
        }
    }

    func test_presented_case_child_mutation_with_reentrant_parent_read() async {
        let parent = ViewModel<Parent>(state: .init(destination: .child(.init())))
        guard let child = parent.presentedModel(\.child).wrappedValue else {
            return XCTFail("child not presented")
        }

        let notified = expectation(description: "parent observer notified")
        withPerceptionTracking {
            _ = parent.destination
        } onChange: {
            // Reads the parent's state from inside the notification, like a synchronous SwiftUI update.
            MainActor.assumeIsolated { _ = parent.state }
            notified.fulfill()
        }

        await child.sendAsync(.replace)

        await fulfillment(of: [notified], timeout: 1)
        XCTAssertEqual(parent.state.destination, .child(.init(value: 1)))
    }

    func test_keypath_child_mutation_with_reentrant_parent_read() async {
        let parent = ViewModel<Parent>(state: .init())
        let child = parent.connectedModel(\.keyPathChild)

        let notified = expectation(description: "parent observer notified")
        withPerceptionTracking {
            _ = parent.child
        } onChange: {
            MainActor.assumeIsolated { _ = parent.state }
            notified.fulfill()
        }

        await child.sendAsync(.replace)

        await fulfillment(of: [notified], timeout: 1)
        XCTAssertEqual(parent.state.child.value, 1)
    }
}
