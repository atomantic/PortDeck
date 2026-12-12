import Foundation
import Observation

@MainActor
@Observable
final class BrainReviewModel {
    private(set) var entries: [BrainInboxItem] = []
    private(set) var selectedID: String?
    private(set) var item: BrainInboxItem?
    private(set) var destination: BrainReviewDestination?
    private(set) var isLoadingPage = false
    private(set) var isLoadingItem = false
    private(set) var isSaving = false
    private(set) var hasMore = true
    private(set) var needsStatusCheck = false
    private(set) var pageError: String?
    private(set) var itemError: String?
    private(set) var notice: String?
    private(set) var route: PortOSInstance.Route?
    private var generation = UUID()
    private var itemRequestID = UUID()
    private var cursor: String?
    private var visitedCursors: Set<String> = []
    private var drafts: [BrainReviewDestination: BrainReviewDraft] = [:]
    private var pageRequestID = UUID()

    var draft: BrainReviewDraft? { destination.flatMap { drafts[$0] } }
    var canResolve: Bool {
        item?.needsReview == true && !isSaving && !isLoadingItem && !needsStatusCheck && draft?.extracted != nil
    }

    func selectTarget(_ newRoute: PortOSInstance.Route?) {
        guard route != newRoute else { return }
        route = newRoute
        generation = UUID()
        isSaving = false
        resetQueue()
        showQueue()
        notice = nil
    }

    func showQueue() {
        let requiresStatus = needsStatusCheck
        selectedID = nil
        item = nil
        drafts = [:]
        destination = nil
        itemError = nil
        itemRequestID = UUID()
        isLoadingItem = false
        needsStatusCheck = false
        if requiresStatus { resetQueue() }
    }

    func choose(_ destination: BrainReviewDestination?) {
        guard !isSaving, let item else { return }
        self.destination = destination
        if let destination, drafts[destination] == nil {
            drafts[destination] = BrainReviewDraft(destination: destination, item: item)
        }
    }

    func edit(_ field: String, text: String) {
        guard !isSaving, let destination else { return }
        drafts[destination]?.values[field] = text
    }

    func loadMore(from instance: PortOSInstance, api: PortOSAPIClient, credentials: any CredentialStore) async {
        let route = instance.route
        guard route == self.route, hasMore, !isLoadingPage, let baseURL = instance.baseURL else { return }
        let generation = self.generation
        let requestID = pageRequestID
        let cursor = self.cursor
        isLoadingPage = true
        pageError = nil
        defer {
            if requestID == pageRequestID { isLoadingPage = false }
        }
        do {
            let password = try credentials.password(for: route.id)
            let page = try await api.brainInboxReviewPage(cursor: cursor, baseURL: baseURL, password: password)
            guard isCurrent(generation, route: route, instance: instance), requestID == pageRequestID else { return }
            if let cursor { visitedCursors.insert(cursor) }
            var ids = Set(entries.map(\.id))
            entries.append(contentsOf: page.entries.filter { $0.needsReview && ids.insert($0.id).inserted })
            self.cursor = page.nextCursor
            hasMore = page.nextCursor.map { !$0.isEmpty && !visitedCursors.contains($0) } ?? false
        } catch {
            guard isCurrent(generation, route: route, instance: instance), requestID == pageRequestID else { return }
            pageError = error.portOSDescription(instanceName: instance.displayName)
        }
    }

    func open(_ id: String, from instance: PortOSInstance, api: PortOSAPIClient, credentials: any CredentialStore) async {
        let route = instance.route
        guard route == self.route, !isSaving, let baseURL = instance.baseURL else { return }
        let generation = self.generation
        let requestID = UUID()
        itemRequestID = requestID
        selectedID = id
        item = nil
        destination = nil
        drafts = [:]
        needsStatusCheck = false
        isLoadingItem = true
        itemError = nil
        defer {
            if requestID == itemRequestID { isLoadingItem = false }
        }
        do {
            let password = try credentials.password(for: route.id)
            let entry = try await api.brainInboxItem(id, baseURL: baseURL, password: password)
            guard isCurrent(generation, route: route, instance: instance), requestID == itemRequestID else { return }
            item = entry
            choose(entry.suggestion)
            if !entry.needsReview { await reload(from: instance, api: api, credentials: credentials) }
        } catch PortOSAPIError.server(status: 404, message: _) {
            guard isCurrent(generation, route: route, instance: instance), requestID == itemRequestID else { return }
            itemError = "This capture is no longer available."
            await reload(from: instance, api: api, credentials: credentials)
        } catch {
            guard isCurrent(generation, route: route, instance: instance), requestID == itemRequestID else { return }
            itemError = error.portOSDescription(instanceName: instance.displayName)
        }
    }

    func resolve(on instance: PortOSInstance, api: PortOSAPIClient, credentials: any CredentialStore) async {
        let route = instance.route
        guard route == self.route, canResolve, let item, let draft, let extracted = draft.extracted,
              let baseURL = instance.baseURL else { return }
        let generation = self.generation
        isSaving = true
        itemError = nil
        defer {
            if generation == self.generation { isSaving = false }
        }
        do {
            let password = try credentials.password(for: route.id)
            let fresh = try await api.brainInboxItem(item.id, baseURL: baseURL, password: password)
            guard isCurrent(generation, route: route, instance: instance) else { return }
            guard fresh == item else {
                await updateAfterStatusCheck(fresh, from: instance, api: api, credentials: credentials)
                return
            }
            try await api.resolveBrainReview(id: item.id, destination: draft.destination, extracted: extracted,
                                             baseURL: baseURL, password: password)
            guard isCurrent(generation, route: route, instance: instance) else { return }
            showQueue()
            notice = "Filed in \(draft.destination.label)."
            await reload(from: instance, api: api, credentials: credentials)
        } catch {
            guard isCurrent(generation, route: route, instance: instance) else { return }
            itemError = error.portOSDescription(instanceName: instance.displayName)
            needsStatusCheck = true
            await checkStatus(from: instance, api: api, credentials: credentials)
        }
    }

    func checkStatus(from instance: PortOSInstance, api: PortOSAPIClient, credentials: any CredentialStore) async {
        let route = instance.route
        guard route == self.route, needsStatusCheck, !isLoadingItem, let id = selectedID,
              let baseURL = instance.baseURL else { return }
        let generation = self.generation
        let requestID = itemRequestID
        isLoadingItem = true
        defer {
            if requestID == itemRequestID { isLoadingItem = false }
        }
        do {
            let password = try credentials.password(for: route.id)
            let fresh = try await api.brainInboxItem(id, baseURL: baseURL, password: password)
            guard isCurrent(generation, route: route, instance: instance), requestID == itemRequestID else { return }
            await updateAfterStatusCheck(fresh, from: instance, api: api, credentials: credentials)
        } catch PortOSAPIError.server(status: 404, message: _) {
            guard isCurrent(generation, route: route, instance: instance), requestID == itemRequestID else { return }
            needsStatusCheck = false
            item = nil
            itemError = "This capture is no longer available."
            await reload(from: instance, api: api, credentials: credentials)
        } catch {
            guard isCurrent(generation, route: route, instance: instance), requestID == itemRequestID else { return }
            itemError = "Couldn’t verify the current status. Check again before filing."
        }
    }

    private func updateAfterStatusCheck(
        _ fresh: BrainInboxItem, from instance: PortOSInstance, api: PortOSAPIClient, credentials: any CredentialStore
    ) async {
        if let previous = item, fresh != previous, fresh.needsReview {
            for (destination, previousDraft) in drafts {
                let original = BrainReviewDraft(destination: destination, item: previous)
                var updated = BrainReviewDraft(destination: destination, item: fresh)
                for (field, value) in previousDraft.values where original.values[field] != value {
                    updated.values[field] = value
                }
                drafts[destination] = updated
            }
            itemError = "This capture changed. Review the current capture and fields before filing."
        }
        needsStatusCheck = false
        item = fresh
        if !fresh.needsReview {
            itemError = nil
            await reload(from: instance, api: api, credentials: credentials)
        }
    }

    private func resetQueue() {
        pageRequestID = UUID()
        entries = []
        cursor = nil
        visitedCursors = []
        isLoadingPage = false
        pageError = nil
        hasMore = true
    }

    func reload(from instance: PortOSInstance, api: PortOSAPIClient, credentials: any CredentialStore) async {
        guard route == instance.route else { return }
        resetQueue()
        await loadMore(from: instance, api: api, credentials: credentials)
    }

    private func isCurrent(_ generation: UUID, route: PortOSInstance.Route, instance: PortOSInstance) -> Bool {
        generation == self.generation && route == instance.route && !Task.isCancelled
    }
}
