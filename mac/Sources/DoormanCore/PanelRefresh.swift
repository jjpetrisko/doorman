/// Panel appearance, window focus and app activation can all arrive for one click.
@MainActor
package final class PanelRefresh {
    private var pending: Task<Void, Never>?

    package init() {}

    @discardableResult
    package func start<Value: Sendable>(
        read: @escaping @Sendable () -> Value,
        apply: @escaping @MainActor (Value) -> Void
    ) -> Task<Void, Never> {
        if let pending { return pending }
        let task = Task { [weak self] in
            let value = await Task.detached(priority: .utility, operation: read).value
            guard let self, !Task.isCancelled else { return }
            self.pending = nil
            apply(value)
        }
        pending = task
        return task
    }

    /// A permission prompt has a newer answer than an outstanding background check.
    package func invalidate() {
        pending?.cancel()
        pending = nil
    }
}
