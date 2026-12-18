import SwiftUI
import TermosDesign
import TermosRoutes
import TermosStore

/// Saved routes with their live state, and the switch that turns routes on for this run.
struct RoutesView: View {
    @Bindable var window: WindowModel
    @Environment(\.localizer) private var l

    private var environment: AppEnvironment { window.environment }
    private var library: Library { environment.library }
    private var routing: RouteController { environment.routing }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                StorageWarningBanner().padding(.bottom, 16)
                ScreenHeader(overline: l(.routesEnabledOverline, enabledCount), title: l(.sidebarRoutes)) {
                    EmptyView()
                }
                .padding(.bottom, 20)
                if library.routes.isEmpty {
                    emptyState
                } else {
                    RouteAccessCard(window: window, enabledCount: enabledCount)
                        .padding(.bottom, 20)
                    VStack(alignment: .leading, spacing: 10) {
                        ForEach(library.routes) { route in
                            RouteCard(route: route, window: window)
                        }
                    }
                    Label { Text(verbatim: l(.routesVPNNote)) } icon: { Image(systemName: "info.circle") }
                        .font(PrismTextStyle.caption.font)
                        .foregroundStyle(PrismColorToken.inkTertiary)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.top, 16)
                        .padding(.horizontal, 4)
                }
            }
            .padding(.horizontal, 24)
            .padding(.top, 8)
            .padding(.bottom, 32)
        }
        .fadingUnderToolbar()
        .background(WindowBackdrop(colors: [.blue, .violet, .teal], intensity: 0.8))
        .toolbar {
            ToolbarSpacer(.flexible)
            ToolbarItem(placement: .automatic) {
                ToolbarGroup {
                    ToolbarTextButton(l(.routesNew), systemImage: "plus") {
                        window.newRoute()
                    }
                    .help(Text(verbatim: l(.routesNewHelp)))
                }
            }
            .sharedBackgroundVisibility(.hidden)
        }
    }

    private var enabledCount: Int { library.routes.filter(\.enabled).count }

    private var emptyState: some View {
        ServiceEmptyCard(systemImage: "arrow.triangle.branch", title: l(.routesEmptyTitle), message: l(.routesEmptyMessage)) {
            Button { window.newRoute() } label: { Text(verbatim: l(.routesNew)) }
                .buttonStyle(.prismPrimary)
        }
    }
}

/// Whether routes are on for this run. Turning them on is the only action that shows the
/// system password dialog.
private struct RouteAccessCard: View {
    let window: WindowModel
    let enabledCount: Int
    @Environment(\.localizer) private var l

    private var routing: RouteController { window.environment.routing }

    var body: some View {
        let content = self.content
        GlassCard {
            HStack(alignment: .center, spacing: 14) {
                Image(systemName: content.symbol)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(content.tint)
                    .frame(width: 34, height: 34)
                    .background(RoundedRectangle(cornerRadius: PrismRadius.field, style: .continuous).fill(PrismColorToken.hairline))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: content.title)
                        .prismText(.cardTitle)
                        .foregroundStyle(PrismColorToken.inkPrimary)
                    Text(verbatim: content.message)
                        .font(PrismTextStyle.caption.font)
                        .foregroundStyle(content.isError ? PrismColorToken.statusBadText : PrismColorToken.inkSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 12)
                action
            }
        }
        .overlay {
            if content.emphasized {
                RoundedRectangle(cornerRadius: PrismRadius.card, style: .continuous)
                    .strokeBorder(PrismColorToken.accent, lineWidth: 1.5)
                    .allowsHitTesting(false)
            }
        }
        .accessibilityElement(children: .contain)
    }

    private struct Content {
        var symbol: String
        var tint: PrismColorToken
        var title: String
        var message: String
        var isError = false
        var emphasized = false
    }

    private var content: Content {
        switch routing.access {
        case .off:
            if enabledCount > 0 {
                return Content(symbol: "pause.circle", tint: .statusWarnText, title: l(.routesAccessOffTitle),
                               message: l(.routesAccessOffMessage, enabledCount), emphasized: true)
            }
            return Content(symbol: "pause.circle", tint: .inkTertiary, title: l(.routesAccessOffTitle), message: l(.routesAccessIdleMessage))
        case .starting:
            return Content(symbol: "lock", tint: .accent, title: l(.routesAccessStartingTitle), message: l(.routesAccessStartingMessage))
        case .on:
            return Content(symbol: "checkmark.circle", tint: .statusOkText, title: l(.routesAccessOnTitle), message: l(.routesAccessOnMessage))
        case .unavailable(let error):
            return Content(symbol: "exclamationmark.triangle", tint: .statusBadText, title: l(.routesAccessFailedTitle),
                           message: RoutePresentation.accessError(error, l), isError: true)
        case .ended:
            return Content(symbol: "exclamationmark.triangle", tint: .statusWarnText, title: l(.routesAccessEndedTitle),
                           message: l(.routesAccessEndedMessage), isError: false, emphasized: true)
        }
    }

    @ViewBuilder
    private var action: some View {
        switch routing.access {
        case .off:
            Button { turnOn() } label: { Text(verbatim: l(.routesTurnOn)) }
                .buttonStyle(enabledCount > 0 ? .prism(.primary, size: .small) : .prism(.secondary, size: .small))
        case .starting:
            ProgressView().controlSize(.small)
        case .on:
            Button { Task { await routing.turnOff() } } label: { Text(verbatim: l(.routesTurnOff)) }
                .buttonStyle(.prism(.secondary, size: .small))
        case .unavailable:
            Button { turnOn() } label: { Text(verbatim: l(.routesTryAgain)) }
                .buttonStyle(.prism(.primary, size: .small))
        case .ended:
            Button { turnOn() } label: { Text(verbatim: l(.routesTurnOn)) }
                .buttonStyle(.prism(.primary, size: .small))
        }
    }

    private func turnOn() {
        let prompt = l(.routesPrompt)
        Task { await routing.turnOn(prompt: prompt) }
    }
}

private struct RouteCard: View {
    let route: NetworkRouteSnapshot
    let window: WindowModel
    @Environment(\.localizer) private var l

    var body: some View {
        let environment = window.environment
        let state = RoutePresentation.status(environment.routing.statuses[route.id], route: route, library: environment.library, l)
        let isSelected = window.routeEditor?.routeID == route.id
        let enabled = Binding(
            get: { route.enabled },
            set: { value in Task { await window.actions.setRouteEnabled(value, route: route.id) } }
        )
        ServiceRowCard(
            symbol: .system(RoutePresentation.symbol(route)),
            tint: .violet,
            title: RoutePresentation.title(route),
            subtitle: subtitle,
            isSelected: isSelected
        ) {
            if route.enabled, let detail = state.detail {
                Text(verbatim: detail)
                    .prismText(.caption)
                    .foregroundStyle(state.isProblem ? PrismColorToken.statusBadText : PrismColorToken.inkTertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            // Under the text: beside the switch these buttons would leave the name no room.
            if state.canReplace || (route.enabled && !state.offers.isEmpty) {
                offers(state)
            }
        } actions: {
            StatusLabel(state.text, status: state.status, size: .small)
            Toggle(isOn: enabled) { EmptyView() }
                .toggleStyle(PrismSwitchToggleStyle())
                .fixedSize()
                .accessibilityLabel(Text(verbatim: l(.routeEnableNamed, RoutePresentation.title(route))))
        }
        .onTapGesture { window.editRoute(route.id) }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
        .accessibilityHint(Text(verbatim: l(.routeEditHint)))
        .contextMenu {
            Button { window.editRoute(route.id) } label: { Text(verbatim: l(.routeEdit)) }
            Button { enabled.wrappedValue.toggle() } label: { Text(verbatim: route.enabled ? l(.routeDisable) : l(.routeEnable)) }
            Divider()
            Button(role: .destructive) { window.pendingDeletion = .route(route) } label: { Text(verbatim: l(.routeDelete)) }
        }
        .accessibilityAction(named: Text(verbatim: route.enabled ? l(.routeDisable) : l(.routeEnable))) { enabled.wrappedValue.toggle() }
        .accessibilityAction(named: Text(verbatim: l(.routeDelete))) { window.pendingDeletion = .route(route) }
    }

    @ViewBuilder private func offers(_ state: RouteStatusText) -> some View {
        HStack(spacing: PrismSpacing.s8) {
            if state.canReplace {
                Button { Task { await window.actions.replaceExistingRoute(route.id) } } label: { Text(verbatim: l(.routeReplace)) }
                    .buttonStyle(.prism(.secondary, size: .small))
                    .help(Text(verbatim: l(.routeReplaceHelp)))
            }
            if route.enabled {
                ForEach(state.offers, id: \.name) { interface in
                    let name = RoutePresentation.offerName(interface)
                    Button { Task { await window.actions.useInterface(interface, forRoute: route.id) } } label: {
                        Text(verbatim: l(.routeUseInterface, name))
                    }
                    .buttonStyle(.prism(.secondary, size: .small))
                    .help(Text(verbatim: l(.routeUseInterfaceHelp, name)))
                }
            }
        }
        .padding(.top, PrismSpacing.s4)
    }

    private var subtitle: String {
        let destination = route.name.isEmpty ? nil : RoutePresentation.destination(route)
        let way = RoutePresentation.way(route, l)
        return [destination, way].compactMap { $0 }.joined(separator: " \u{2192} ")
    }
}
