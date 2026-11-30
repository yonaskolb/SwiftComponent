import Foundation
import SwiftUI
import Combine
import os
import Dependencies

@MainActor
class ComponentStore<Model: ComponentModel>: PendingTaskTracking {
    
    enum StateStorage {
        case root(Model.State)
        case binding(StateBinding<Model.State>)
        
        var state: Model.State {
            switch self {
            case .root(let state): return state
            case .binding(let binding): return binding.state
            }
        }
    }
    private struct PresentedChild {
        weak var store: (any PresentedStore)?
        let isPresent: (Model.State) -> Bool
    }
    var children: [ConnectionID: WeakRef] = [:]
    private var presentedChildren: [UUID: PresentedChild] = [:]
    /// The child that `route` presents, when the route owns that child's state.
    private weak var routeChild: (any PresentedStore)?
    /// Set on a presented child: whether its parent still holds its state.
    fileprivate var isPresentInParent: (() -> Bool)?
    fileprivate var hasBeenPresented = false
    fileprivate var onDetach: (() -> Void)?
    /// A detached store is left out of graph lookups, and its path goes to the next presentation.
    private(set) var isDetached = false
    private var stateStorage: StateStorage
    var path: ComponentPath
    let graph: ComponentGraph
    var dependencies: ComponentDependencies
    var componentName: String { Model.baseName }
    private var eventsInProgress = 0
    var previewTaskDelay: TimeInterval = 0
    private(set) var tasksByID: [String: CancellableTask] = [:]
    var cancelledTasks: Set<String> = []
    private var tasks: [UUID: CancellableTask] = [:]
    /// Leaves out a non-awaited appear, which `Step.appear(await: false)` lets outlive its step.
    var hasPendingTasks: Bool { tasks.keys.contains { $0 != appearanceTaskID } }
    private var appearanceTask: CancellableTask?
    private var appearanceTaskID: UUID?
    let stateChanged = PassthroughSubject<Model.State, Never>()
    let routeChanged = PassthroughSubject<Model.Route?, Never>()
    let environmentChanged = PassthroughSubject<Model.Environment, Never>()
    var environment: Model.Environment {
        didSet {
            environmentChanged.send(environment)
        }
    }
    let logger: Logger
    var logEvents: Set<EventSimpleType> = []
    var logChildEvents: Bool = true
    var modelCancellables: Set<AnyCancellable> = []
    
    let _$observationRegistrar = PerceptionRegistrar(
        isPerceptionCheckingEnabled: _isStorePerceptionCheckingEnabled
    )
    
    var state: Model.State {
        get {
            _$observationRegistrar.access(self, keyPath: \.state)
            return stateStorage.state
        }
        set {
            guard !areMaybeEqual(stateStorage.state, newValue) else { return }
            if let old = stateStorage.state as? any ObservableState,
               let new = newValue as? any ObservableState,
               old._$id == new._$id {
                writeStorage(newValue)
            } else {
                self._$observationRegistrar.withMutation(of: self, keyPath: \.state) {
                    writeStorage(newValue)
                }
            }
            stateChanged.send(newValue)
        }
    }

    /// Writes without holding access to `stateStorage` while a binding passes the value up to
    /// a parent. Observers notified during that write (SwiftUI can re-render synchronously) may
    /// read this store's state, which would otherwise be a fatal exclusivity conflict. They see the
    /// old value, and a write they make is overwritten by the copy that lands here.
    private func writeStorage(_ newValue: Model.State) {
        detachChildren(dismissedBy: newValue)
        switch stateStorage {
        case .root:
            stateStorage = .root(newValue)
        case .binding(let binding):
            guard let isPresentInParent else {
                binding.state = newValue
                return
            }
            // An ancestor dismissed this child without going through its parent.
            if hasBeenPresented, !isPresentInParent() {
                detach(keeping: newValue)
                return
            }
            binding.state = newValue
            if !hasBeenPresented, isPresentInParent() {
                hasBeenPresented = true
            }
        }
    }
    
    /// A dismissed child's work can outlive its view. Detaching it keeps its later writes out of
    /// this state, and out of the next presentation, which gets a new store.
    private func detachChildren(dismissedBy newValue: Model.State) {
        guard !presentedChildren.isEmpty else { return }
        let oldValue = stateStorage.state
        for (id, child) in presentedChildren {
            guard let store = child.store else {
                presentedChildren[id] = nil
                continue
            }
            let isPresent = child.isPresent(newValue)
            // Already gone before this write means an ancestor dismissed it.
            let isDismissed = child.isPresent(oldValue) ? !isPresent : store.hasBeenPresented
            if isDismissed {
                store.detach()
            } else if isPresent {
                store.hasBeenPresented = true
            }
        }
    }

    private func forgetPresentedChild(_ id: UUID) {
        guard let store = presentedChildren.removeValue(forKey: id)?.store else { return }
        children = children.filter { $0.value.value !== store }
    }

    func detach() {
        detach(keeping: stateStorage.state)
    }

    func setRouteChild<Child: ComponentModel>(_ store: ComponentStore<Child>) {
        routeChild = store
    }

    /// A route child owns its state, so its late writes can't reach this store's state. Detaching
    /// it still keeps it out of graph lookups and stops it releasing the next route child's path.
    private func detachRouteChild() {
        routeChild?.detach()
        routeChild = nil
    }

    /// A route and the child it presents, for a test branch to put back.
    struct PresentedRoute {
        let route: Model.Route?
        fileprivate let child: (any PresentedStore)?
    }

    var presentedRoute: PresentedRoute {
        PresentedRoute(route: route, child: routeChild)
    }

    func restore(_ presentedRoute: PresentedRoute) {
        if routeChild !== presentedRoute.child {
            detachRouteChild()
        }
        // The branch may have dismissed it. It owns its state, so detaching it lost nothing.
        presentedRoute.child?.reattach()
        routeChild = presentedRoute.child
        route = presentedRoute.route
    }

    fileprivate func reattach() {
        guard isDetached else { return }
        isDetached = false
        if let route {
            graph.addRoute(store: self, route: route)
        }
    }

    private func detach(keeping state: Model.State) {
        stateStorage = .root(state)
        isPresentInParent = nil
        isDetached = true
        graph.releasePath(of: self)
        onDetach?()
        onDetach = nil
    }
    
    let id = UUID()
    var route: Model.Route? {
        didSet {
            if route == nil {
                detachRouteChild()
            }
            routeChanged.send(route)
            guard !isDetached else { return }
            if let route = route {
                graph.addRoute(store: self, route: route)
            } else {
                graph.removeRoute(store: self)
            }
        }
    }
    var modelContext: ModelContext<Model>!
    var model: Model!
    var cancellables: Set<AnyCancellable> = []
    private var mutations: [Mutation] = []
    var sendGlobalEvents = true
    var presentationMode: Binding<PresentationMode>?
    private var lastSource: Source? // used to get at the original source of a mutation, due to no source info on dynamic member lookup
    public var events = PassthroughSubject<Event, Never>()
    private var subscriptions: Set<AnyCancellable> = []
    var stateDump: String { dumpToString(state) }
    var outputHandler: ((Model.Output, Source) async -> Void)? = nil

    convenience init(state: StateStorage, path: ComponentPath?, graph: ComponentGraph, route: Model.Route? = nil) where Model.Environment == EmptyEnvironment {
        self.init(state: state, path: path, graph: graph, environment: EmptyEnvironment(), route: route)
    }
    
    init(state: StateStorage, path: ComponentPath?, graph: ComponentGraph, environment: Model.Environment, route: Model.Route? = nil) {
        self.stateStorage = state
        
        self.graph = graph
        self.environment = environment
        let path = path?.appending(Model.self) ?? ComponentPath(Model.self)
        self.path = path
        self.dependencies = ComponentDependencies()
        self.logger = Logger(subsystem: "SwiftComponent", category: path.string)
        let modelContext = ModelContext(store: self)
        self.model = Model(context: modelContext)
        self.modelContext = modelContext
        if let route = route {
            model.connect(route: route)
            self.route = route
        }
        events
            .receive(on: DispatchQueue.main)
            .sink { [weak self] event in
                MainActor.assumeIsolated {
                	self?.model.handle(event: event)
            	}
    		}
    		.store(in: &subscriptions)
    }
    
    deinit {
        modelCancellables = []
        children = [:]
        
        tasksByID.forEach { $0.value.cancel() }
        tasksByID = [:]
        tasks.values.forEach { $0.cancel() }
        tasks = [:]
        // TODO: update to isolated deinit in Swift 6.2
        //cancelTasks()
    }
    
    func cancelTasks() {
        tasksByID.forEach { $0.value.cancel() }
        tasksByID = [:]
        tasks.values.forEach { $0.cancel() }
        tasks = [:]
    }
    
    @MainActor
    private func startEvent() {
        eventsInProgress += 1
    }
    
    @MainActor
    fileprivate func sendEvent(type: EventType, start: Date, mutations: [Mutation], source: Source) {
        eventsInProgress -= 1
        if eventsInProgress < 0 {
            assertionFailure("Parent count is \(eventsInProgress), but should only be 0 or more")
        }
        let event = Event(type: type, storeID: id, componentPath: path, start: start, end: Date(), mutations: mutations, depth: eventsInProgress, source: source)
        events.send(event)
        log(event)
        guard sendGlobalEvents else { return }
        EventStore.shared.send(event)
    }
    
    func log(_ event: Event) {
        if logEvents.contains(event.type.type) {
            let details = event.type.details
            let eventString = "\(event.type.title.lowercased())\(details.isEmpty ? "" : ": ")\(details)"
            //            let relativePath = event.path.relative(to: self.path).string
            //            logger.info("\(relativePath)\(relativePath.isEmpty ? "" : ": ")\(eventString)")
            print("Component \(event.path.string).\(eventString)")
        }
    }
    
    @MainActor
    func processAction(_ action: Model.Action, source: Source) {
        lastSource = source
        addTask { @MainActor in
            await self.processAction(action, source: source)
        }
    }
    
    @MainActor
    func processAction(_ action: Model.Action, source: Source) async {
        let eventStart = Date()
        startEvent()
        mutations = []
        await model.handle(action: action)
        sendEvent(type: .action(action), start: eventStart, mutations: mutations, source: source)
    }
    
    func processInput(_ input: Model.Input, source: Source) {
        lastSource = source
        addTask { @MainActor in
            await self.processInput(input, source: source)
        }
    }
    
    @MainActor
    func processInput(_ input: Model.Input, source: Source) async {
        let eventStart = Date()
        startEvent()
        mutations = []
        await model.handle(input: input)
        sendEvent(type: .input(input), start: eventStart, mutations: mutations, source: source)
    }
    
    func onOutput(_ handle: @MainActor @escaping (Model.Output, Event) -> Void) -> Self {
        self.onEvent(includeGrandchildren: false) { event in
            if case let .output(output) = event.type, let output = output as? Model.Output {
                handle(output, event)
            }
        }
    }

    func onAction(_ handle: @MainActor @escaping (Model.Action, Event) -> Void) -> Self {
        self.onEvent(includeGrandchildren: false) { event in
            if case let .action(action) = event.type, let action = action as? Model.Action {
                handle(action, event)
            }
        }
    }

    @discardableResult
    func onEvent(includeGrandchildren: Bool, _ handle: @MainActor @escaping (Event) -> Void) -> Self {
        self.events
            .sink { [weak self, id] event in
                guard includeGrandchildren || event.storeID == id else { return }
                self?.addTask { @MainActor in
                    handle(event)
                }
            }
            .store(in: &cancellables)
        return self
    }
}

// MARK: View Accessors
extension ComponentStore {
    
    @MainActor
    func binding<Value>(_ keyPath: WritableKeyPath<Model.State, Value>, file: StaticString = #filePath, line: UInt = #line) -> Binding<Value> {
        Binding(
            get: { self.state[keyPath: keyPath] },
            set: { value in
                guard self.setBindingValue(keyPath, value, file: file, line: line) else { return }
                
                self.addTask { @MainActor in
                    await self.model.binding(keyPath: keyPath)
                }
            }
        )
    }
    
    /// called from test step
    @MainActor
    func setBinding<Value>(_ keyPath: WritableKeyPath<Model.State, Value>, _ value: Value, file: StaticString = #filePath, line: UInt = #line) async {
        guard self.setBindingValue(keyPath, value, file: file, line: line) else { return }
        await self.model.binding(keyPath: keyPath)
    }
    
    @MainActor
    private func setBindingValue<Value>(_ keyPath: WritableKeyPath<Model.State, Value>, _ value: Value, file: StaticString, line: UInt) -> Bool {
        let start = Date()
        let oldState = self.state
        let oldValue = self.state[keyPath: keyPath]
        // don't continue if change doesn't lead to state change
        guard !areMaybeEqual(oldValue, value) else { return false }
        
        self.startEvent()
        self.state[keyPath: keyPath] = value
        let mutation = Mutation(keyPath: keyPath, value: value, oldState: oldState)
        self.sendEvent(type: .binding(mutation), start: start, mutations: [mutation], source: .capture(file: file, line: line))
        return true
    }
    
}

// MARK: ComponentView Accessors
extension ComponentStore {
    
    @MainActor
    func appear(first: Bool, file: StaticString = #filePath, line: UInt = #line) {
        let taskID = UUID()
        appearanceTaskID = taskID
        appearanceTask = addTask(id: taskID) { @MainActor in
            await self.appear(first: first, file: file, line: line)
        }
    }
    
    @MainActor
    func appear(first: Bool, file: StaticString = #filePath, line: UInt = #line) async {
        let start = Date()
        startEvent()
        mutations = []
        if first {
            await model?.firstAppear()
        }
        await model?.appear()
        sendEvent(type: .view(.appear(first: first)), start: start, mutations: self.mutations, source: .capture(file: file, line: line))
    }
    
    @MainActor
    func disappear(file: StaticString = #filePath, line: UInt = #line) async {
        let start = Date()
        startEvent()
        mutations = []
        await model.disappear()
        sendEvent(type: .view(.disappear), start: start, mutations: self.mutations, source: .capture(file: file, line: line))

        appearanceTask?.cancel()
        appearanceTask = nil
    }
    
    @MainActor
    func disappear(file: StaticString = #filePath, line: UInt = #line) {
        addTask { @MainActor in
            await self.disappear()
        }
    }
    
    @MainActor
    func bodyAccessed(start: Date, file: StaticString = #filePath, line: UInt = #line) {
        if graph.sendViewBodyEvents {
            startEvent()
            sendEvent(type: .view(.body), start: start, mutations: self.mutations, source: .capture(file: file, line: line))
        }
    }
    
    @MainActor
    func setPresentationMode(_ presentationMode: Binding<PresentationMode>) {
        self.presentationMode = presentationMode
    }
}

// MARK: Model Accessors
extension ComponentStore {
    
    @MainActor
    func mutate<Value>(_ keyPath: WritableKeyPath<Model.State, Value>, value: Value, animation: Animation? = nil, source: Source?) {
        // we can't get the source in dynamic member lookup, so just use the original action or input
        let source = source ?? lastSource ?? .capture()
        let start = Date()
        startEvent()
        
        let oldState = stateStorage.state
        let mutation = Mutation(keyPath: keyPath, value: value, oldState: oldState)
        self.mutations.append(mutation)
        if let animation {
            withAnimation(animation) {
                self.state[keyPath: keyPath] = value
            }
        } else {
            self.state[keyPath: keyPath] = value
        }
        sendEvent(type: .mutation(mutation), start: start, mutations: [mutation], source: source)
        //print(diff(oldState, self.state) ?? "  No state changes")
    }
    
    @MainActor
    func output(_ output: Model.Output, source: Source) {
        addTask {
            await self.output(output, source: source)
        }
    }

    @MainActor
    func output(_ output: Model.Output, source: Source) async {
        startEvent()
        await self.outputHandler?(output, source)
        self.sendEvent(type: .output(output), start: Date(), mutations: [], source: source)
    }

    @MainActor
    func task<R>(_ name: String, cancellable: Bool, source: Source, _ task: @MainActor @escaping () async throws -> R, catch catchError: (Error) -> Void) async {
        do {
            try await self.task(name, cancellable: cancellable, source: source, task)
        } catch {
            catchError(error)
        }
    }
    
    @MainActor
    // TODO: combine with bottom
    func task<R>(_ name: String, cancellable: Bool, source: Source,  _ task: @escaping () async -> R) async -> R {
        let cancelID = name
        
        if previewTaskDelay > 0 {
            try? await Task.sleep(nanoseconds: UInt64(1_000_000_000.0 * previewTaskDelay))
        }
        
        let start = Date()
        startEvent()
        mutations = []
        if cancellable {
            cancelTask(cancelID: cancelID)
        }
        let task = Task { @MainActor in
            await task()
        }
        addTask(task, cancelID: cancelID)
        let value = await task.value
        tasksByID[cancelID] = nil
        let result = TaskResult(name: name, result: .success(value))
        sendEvent(type: .task(result), start: start, mutations: mutations, source: source)
        return value
    }
    
    @MainActor
    @discardableResult
    func task<R>(_ name: String, cancellable: Bool, source: Source, _ task: @escaping () async throws -> R) async throws -> R {
        let cancelID = name
        let start = Date()
        startEvent()
        mutations = []
        if previewTaskDelay > 0 {
            try? await Task.sleep(nanoseconds: UInt64(1_000_000_000.0 * previewTaskDelay))
        }
        do {
            if cancellable {
                cancelTask(cancelID: cancelID)
            }
            
            let task = Task { @MainActor in
                try await task()
            }
            addTask(task, cancelID: cancelID)
            let value = try await task.value
            tasksByID[cancelID] = nil
            sendEvent(type: .task(TaskResult(name: name, result: .success(value))), start: start, mutations: mutations, source: source)
            return value
        } catch {
            if !(error is CancellationError) {
                sendEvent(type: .task(TaskResult(name: name, result: .failure(error))), start: start, mutations: mutations, source: source)
            }
            throw error
        }
    }
    
    @MainActor
    func addTask(_ name: String, cancellable: Bool, source: Source,  _ task: @escaping () async -> Void) {
        let cancelID = name

        let start = Date()
        startEvent()
        mutations = []
        if cancellable {
            cancelTask(cancelID: cancelID)
        }
        let task = Task { @MainActor in
            await task()
            tasksByID[cancelID] = nil
        }
        addTask(task, cancelID: cancelID)
        let result = TaskResult(name: name, result: .success(()))
        sendEvent(type: .task(result), start: start, mutations: mutations, source: source)
    }

    func cancelTask(cancelID: String) {
        cancelledTasks.insert(cancelID)
        if let previousTask = tasksByID[cancelID] {
            previousTask.cancel()
            tasksByID[cancelID] = nil
        }
    }
    
    func addTask(_ task: CancellableTask, cancelID: String) {
        cancelledTasks.remove(cancelID)
        tasksByID[cancelID] = task
    }
    
    @discardableResult
    func addTask(id taskID: UUID = UUID(), _ handle: @escaping () async -> Void) -> CancellableTask {
        let task = Task { @MainActor in
            await handle()
            tasks[taskID] = nil
        }
        tasks[taskID] = task
        return task
    }

    /// Returns the components whose unnamed tasks were still running when `timeout` passed.
    /// A cancelled run returns nothing, since it isn't a pending-task failure.
    /// Named tasks in `tasksByID` are long-lived by design and aren't waited on, and neither is
    /// a non-awaited appear.
    func waitForPendingTasks(timeout: TimeInterval) async -> [String] {
        let deadline = Date().addingTimeInterval(timeout)
        var yields = 0
        repeat {
            if Task.isCancelled {
                return []
            }
            if yields < 100 {
                await Task.yield()
                yields += 1
            } else {
                try? await Task.sleep(nanoseconds: 1_000_000)
            }
            if graph.componentsWithPendingTasks.isEmpty {
                return []
            }
        } while Date() < deadline
        return graph.componentsWithPendingTasks
    }
    
    @MainActor
    func present(_ route: Model.Route, source: Source) {
        // Before the new child is made, so it doesn't pick up the old one's route.
        detachRouteChild()
        _ = model.connect(route: route)
        self.route = route
        startEvent()
        sendEvent(type: .route(route), start: Date(), mutations: [], source: source)
    }
    
    func dismissRoute(source: Source) {
        if route != nil {
            DispatchQueue.main.async {
                self.startEvent()
                self.route = nil
                self.sendEvent(type: .dismissRoute, start: Date(), mutations: [], source: source)
            }
        }
    }
}

protocol CancellableTask {
    func cancel()
}

extension Task: CancellableTask {}

public enum ScopedState<Parent, Child> {
    case value(Child)
    case binding(Binding<Child>)
    case stateBinding(StateBinding<Child>, id: AnyHashable?)
    case keyPath(WritableKeyPath<Parent, Child>)
    case optionalKeyPath(WritableKeyPath<Parent, Child?>, fallback: Child)
    case optionalCase(StateBinding<Child>, id: AnyHashable, isPresent: (Parent) -> Bool)
    
    var id: AnyHashable? {
        switch self {
        case .value:
            nil
        case .binding:
            nil
        case .stateBinding(_, let id):
            id
        case .keyPath(let keyPath):
            keyPath
        case .optionalKeyPath(let keyPath, _):
            keyPath
        case .optionalCase(_, let id, _):
            id
        }
    }

    /// Whether the parent still holds the child's state. Nil for children that can't be dismissed.
    var isPresent: ((Parent) -> Bool)? {
        switch self {
        case .optionalKeyPath(let keyPath, _):
            { $0[keyPath: keyPath] != nil }
        case .optionalCase(_, _, let isPresent):
            isPresent
        case .value, .binding, .stateBinding, .keyPath:
            nil
        }
    }
}

@MainActor
fileprivate protocol PresentedStore: AnyObject {
    var hasBeenPresented: Bool { get set }
    func detach()
    /// Only for a route child, which keeps its own state while detached.
    func reattach()
}

extension ComponentStore: PresentedStore {}

// MARK: Scoping
extension ComponentStore {
    
    private func keyPathBinding<Value>(_ keyPath: WritableKeyPath<Model.State, Value>) -> StateBinding<Value> {
        StateBinding(
            get: { self.stateStorage.state[keyPath: keyPath] },
            // Edits a copy, so the observers notified by the nested setter can read this store.
            set: {
                var state = self.stateStorage.state
                state[keyPath: keyPath] = $0
                self.writeStorage(state)
            }
        )
    }
    
    private func optionalBinding<ChildState>(state stateKeyPath: WritableKeyPath<Model.State, ChildState?>, value: ChildState) -> StateBinding<ChildState> {
        let optionalBinding = keyPathBinding(stateKeyPath)
        return StateBinding<ChildState> {
            optionalBinding.state ?? value
        } set: {
            optionalBinding.state = $0
        }
    }
    
    func optionalCaseBinding<ChildState, Enum: CasePathable>(state stateKeyPath: WritableKeyPath<Model.State, Enum?>, `case`: CaseKeyPath<Enum, ChildState>, value: ChildState) -> StateBinding<ChildState> {
        StateBinding(
            get: { self.stateStorage.state[keyPath: stateKeyPath]?[case: `case`] ?? value },
            // Edits a copy, so the observers notified by the nested setter can read this store.
            set: {
                var state = self.stateStorage.state
                state[keyPath: stateKeyPath]?[case: `case`] = $0
                self.writeStorage(state)
            }
        )
    }
    
    func caseScopedState<ChildState, Enum: CasePathable>(state statePath: WritableKeyPath<Model.State, Enum?>, case casePath: CaseKeyPath<Enum, ChildState>, value: ChildState) -> ScopedState<Model.State, ChildState> {
        var hasher = Hasher()
        hasher.combine(statePath)
        hasher.combine(casePath)
        // Runs twice per presented child on every write to this store, so the case path is
        // resolved once here. `.is(casePath)` is slower: it extracts through a type-erased path.
        let resolvedCase = AnyCasePath(casePath)
        return .optionalCase(
            optionalCaseBinding(state: statePath, case: casePath, value: value),
            id: hasher.finalize(),
            isPresent: { $0[keyPath: statePath].flatMap(resolvedCase.extract(from:)) != nil }
        )
    }
    
    func syncEvents<Child: ComponentModel>(_ store: ComponentStore<Child>) -> ComponentStore<Child> {
        store.events.sink { [weak self] event in
            guard let self else { return }
            self.events.send(event)
            if self.logChildEvents {
                log(event)
            }
        }
        .store(in: &store.subscriptions)
        
        return store
    }
    
    func scopedStore<Child: ComponentModel>(state: ScopedState<Model.State, Child.State>, environment: Child.Environment, route: Child.Route?) -> ComponentStore<Child> {
        let stateStorage: ComponentStore<Child>.StateStorage
        switch state {
        case .value(let child):
            stateStorage = .root(child)
        case .binding(let binding):
            stateStorage = .binding(.init(binding : binding))
        case .keyPath(let keyPath):
            stateStorage = .binding(keyPathBinding(keyPath))
        case .optionalKeyPath(let keyPath, let fallback):
            stateStorage = .binding(optionalBinding(state: keyPath, value: fallback))
        case .stateBinding(let binding, _), .optionalCase(let binding, _, _):
            stateStorage = .binding(binding)
        }
        let store = ComponentStore<Child>(state: stateStorage, path: self.path, graph: graph, environment: environment, route: route)
        if let isPresent = state.isPresent {
            let id = store.id
            store.hasBeenPresented = isPresent(self.stateStorage.state)
            store.isPresentInParent = { [weak self] in
                self.map { isPresent($0.stateStorage.state) } ?? false
            }
            store.onDetach = { [weak self] in self?.forgetPresentedChild(id) }
            presentedChildren[id] = PresentedChild(store: store, isPresent: isPresent)
        }
        store.dependencies.apply(self.dependencies)
        if route == nil {
            if let existingRoute = graph.getRoute(store: store) {
                store.route = existingRoute
            }
        }
        return store
    }

    func scope<Child: ComponentModel>(state: ScopedState<Model.State, Child.State>, route: Child.Route? = nil, output scopedOutput: OutputHandler<Model, Child>) -> ComponentStore<Child> where Model.Environment == Child.Environment {
        scope(state: state, environment: self.environment, route: route, output: scopedOutput)
    }

    func scope<Child: ComponentModel>(state: ScopedState<Model.State, Child.State>, environment: Child.Environment, route: Child.Route? = nil, output scopedOutput: OutputHandler<Model, Child>) -> ComponentStore<Child> {
        let childStore: ComponentStore<Child> = scopedStore(state: state, environment: environment, route: route)
        childStore.outputHandler = { @MainActor [weak self] output, source in
            guard let self else { return }
            switch scopedOutput{
            case .input(let toInput):
                let input = toInput(output)
                await self.processInput(input, source: source)
            case .output(let toOutput):
                let output = toOutput(output)
                await self.output(output, source: source)
            case .handle(let handle):
                await handle((output: output, model: self.model))
            case .ignore:
                break
            }
        }
        return syncEvents(childStore)
    }
    
    func scope<Child: ComponentModel>(state: ScopedState<Model.State, Child.State>, route: Child.Route? = nil) -> ComponentStore<Child> where Child.Output == Never, Model.Environment == Child.Environment {
        syncEvents(scopedStore(state: state, environment: self.environment, route: route))
    }
    
    func scope<Child: ComponentModel>(state: ScopedState<Model.State, Child.State>, environment: Child.Environment, route: Child.Route? = nil) -> ComponentStore<Child> where Child.Output == Never {
        syncEvents(scopedStore(state: state, environment: environment, route: route))
    }
}

#if canImport(Perception)
private let _isStorePerceptionCheckingEnabled: Bool = {
    if #available(iOS 17, macOS 14, tvOS 17, watchOS 10, *) {
        return false
    } else {
        return true
    }
}()
#endif

#if !os(visionOS)
extension ComponentStore: Perceptible {}
#endif

#if canImport(Observation)
@available(iOS 17, macOS 14, tvOS 17, watchOS 10, *)
extension ComponentStore: Observable {}
#endif

// Similar to SwiftUI.Binding but simpler and seems to fix issues with scope bindings and presentations
public struct StateBinding<State> {
    let get: () -> State
    let set: (State) -> Void
    
    var state: State {
        get { get() }
        nonmutating set { set(newValue) }
    }
}

extension StateBinding {
    init(binding: Binding<State>) {
        self.init(get: { binding.wrappedValue }, set: { binding.wrappedValue = $0 })
    }
}
