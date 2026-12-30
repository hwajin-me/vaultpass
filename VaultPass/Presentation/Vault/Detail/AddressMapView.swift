import SwiftUI
import MapKit
import CoreLocation
import os.log

nonisolated struct AddressCoordinate: Equatable, Sendable {
    let latitude: Double
    let longitude: Double

    var location: CLLocationCoordinate2D { CLLocationCoordinate2D(latitude: latitude, longitude: longitude) }
}

/// Map locations of addresses shown in the detail pane, kept in memory only.
///
/// Privacy: looking an address up sends it to Apple (MapKit search). It happens only when
/// an address section is on screen, once per item revision and address, and never for
/// locked vaults; results are cleared on lock. Addresses and coordinates are never logged.
@MainActor
final class AddressLocationCache {
    static let shared = AddressLocationCache()
    static let capacity = 200

    nonisolated enum Entry: Equatable, Sendable {
        case found(AddressCoordinate)
        case notFound
    }

    private var entries: [String: Entry] = [:]
    private var order: [String] = []
    private let lookup: (String) async throws -> AddressCoordinate?
    private var lockObserver: NSObjectProtocol?
    private let logger = Logger(subsystem: "com.vaultpass", category: "AddressMap")

    init(lookup: ((String) async throws -> AddressCoordinate?)? = nil) {
        self.lookup = lookup ?? { try await AddressLocationCache.search($0) }
        lockObserver = NotificationCenter.default.addObserver(forName: .vaultDidLock, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.removeAll() }
        }
    }

    /// One entry per item revision and address. The address enters the key only as a
    /// process-local hash, so keys never spell an address.
    nonisolated static func key(itemID: String, revision: Date?, field: String, address: String) -> String {
        "\(itemID):\(revision?.timeIntervalSince1970 ?? 0):\(field):\(address.hashValue)"
    }

    func cached(_ key: String) -> Entry? { entries[key] }

    /// Looks the address up unless it is cached, trying each query in turn until one is found
    /// (`PostalAddress.mapLookupQueries`). "Not found" is cached; network failures are not, so
    /// the next appearance tries again.
    func locate(_ queries: [String], key: String) async throws -> Entry {
        if let entry = entries[key] { return entry }
        var coordinate: AddressCoordinate?
        do {
            for query in queries where coordinate == nil {
                try Task.checkCancellation()
                coordinate = try await lookup(query)
            }
        } catch {
            logger.error("Address lookup failed: \(String(describing: type(of: error)), privacy: .public)")
            throw error
        }
        let entry = coordinate.map(Entry.found) ?? .notFound
        store(entry, for: key)
        return entry
    }

    func removeAll() {
        entries.removeAll()
        order.removeAll()
    }

    private func store(_ entry: Entry, for key: String) {
        if entries[key] == nil { order.append(key) }
        entries[key] = entry
        while order.count > Self.capacity { entries[order.removeFirst()] = nil }
    }

    /// Geocodes an address with MapKit, then falls back to a MapKit search. The requests are
    /// made on the main actor, but MapKit runs the lookups on its own queues.
    ///
    /// Fix: Korean addresses were never found — a points-of-interest search limited to
    /// `.address` results does not resolve them; the geocoder does.
    static func search(_ address: String) async throws -> AddressCoordinate? {
        #if DEBUG
        if FixtureIsolation.isCanvas { return nil }
        #endif
        if let request = MKGeocodingRequest(addressString: address) {
            do {
                if let location = try await request.mapItems.first?.location,
                   CLLocationCoordinate2DIsValid(location.coordinate) {
                    return AddressCoordinate(latitude: location.coordinate.latitude, longitude: location.coordinate.longitude)
                }
            } catch let error as MKError where error.code == .placemarkNotFound {
                // Not an address the geocoder knows; the search below may still find it.
            }
        }
        let request = MKLocalSearch.Request()
        request.naturalLanguageQuery = address
        request.resultTypes = .address
        do {
            let response = try await MKLocalSearch(request: request).start()
            guard let coordinate = response.mapItems.first?.location.coordinate,
                  CLLocationCoordinate2DIsValid(coordinate) else { return nil }
            return AddressCoordinate(latitude: coordinate.latitude, longitude: coordinate.longitude)
        } catch let error as MKError where error.code == .placemarkNotFound {
            return nil
        }
    }
}

/// A small Apple Maps preview of an address. Clicking it opens Maps. While it loads, and when the
/// address cannot be placed, one short line takes its place, so the section stays compact.
struct AddressMapView: View {
    /// Opened in Maps: the address as shown.
    let address: String
    /// Looked up in order until one is found (`PostalAddress.mapLookupQueries`).
    var queries: [String]? = nil
    let title: String
    let cacheKey: String
    var cache: AddressLocationCache = .shared

    private enum Phase: Equatable {
        case loading
        case found(AddressCoordinate)
        case unavailable(String)
    }

    @State private var phase: Phase = .loading
    @Environment(\.openURL) private var openURL

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.compact) {
            if case .found(let coordinate) = phase {
                Button { if let url = mapsURL { openURL(url) } } label: {
                    Map(initialPosition: .region(MKCoordinateRegion(center: coordinate.location,
                                                                    latitudinalMeters: Self.spanMeters,
                                                                    longitudinalMeters: Self.spanMeters)),
                        interactionModes: []) {
                        Marker(title, coordinate: coordinate.location)
                    }
                    .id(cacheKey)
                    .allowsHitTesting(false)
                    .frame(height: ControlMetrics.addressMapHeight)
                    .clipShape(RoundedRectangle(cornerRadius: ControlMetrics.cardCornerRadius, style: .continuous))
                }
                .buttonStyle(.plain)
                .help("Open in Maps")
                .accessibilityLabel("Map showing the address")
                .accessibilityHint("Opens this address in the Maps app")
            }
            HStack(spacing: Spacing.headerGap) {
                switch phase {
                case .loading:
                    ProgressView().controlSize(.mini).accessibilityHidden(true)
                    Text("Finding on the map…")
                case .found:
                    EmptyView() // The map carries the Maps logo itself.
                case .unavailable(let reason):
                    Image(systemName: "mappin.slash").accessibilityHidden(true)
                    Text(reason)
                }
                Spacer(minLength: Spacing.headerGap)
                Button("Open in Maps") { if let url = mapsURL { openURL(url) } }
                    .buttonStyle(.borderless)
                    .accessibilityHint("Opens this address in the Maps app")
            }
            .font(Typography.utility)
            .secondaryText()
            .help("Map lookups send this address to Apple.")
        }
        .padding(.vertical, Spacing.formRowVertical)
        .task(id: cacheKey) { await load() }
    }

    /// About three streets around the pin.
    private static let spanMeters: CLLocationDistance = 600

    private var mapsURL: URL? {
        var components = URLComponents()
        components.scheme = "https"
        components.host = "maps.apple.com"
        components.path = "/"
        var query = [URLQueryItem(name: "q", value: address)]
        if case .found(let coordinate) = phase {
            query.append(URLQueryItem(name: "ll", value: "\(coordinate.latitude),\(coordinate.longitude)"))
        }
        components.queryItems = query
        return components.url
    }

    private func load() async {
        if let entry = cache.cached(cacheKey) { return apply(entry) }
        phase = .loading
        do {
            let entry = try await cache.locate(queries ?? [address], key: cacheKey)
            guard !Task.isCancelled else { return }
            apply(entry)
        } catch is CancellationError {
            // The section scrolled away or the item changed; the next appearance retries.
        } catch {
            phase = .unavailable("Map unavailable right now.")
        }
    }

    private func apply(_ entry: AddressLocationCache.Entry) {
        switch entry {
        case .found(let coordinate): phase = .found(coordinate)
        case .notFound: phase = .unavailable("Not found on the map.")
        }
    }
}

#if DEBUG
#Preview("Address Map View") {
    AddressMapView(address: "Sample Avenue", title: "Office", cacheKey: "sample", cache: AddressLocationCache(lookup: { _ in nil }))
}
#endif
