import SwiftUI
import MapKit
import CoreLocation

struct StationDetailView: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    let station: FuelStation
    let userLocation: CLLocation?
    // A free user may view only the selected fuel. Unpriced stations must not
    // disclose other fuels' prices via this detail screen.
    let visibleFuelType: FuelType?

    let retainedSearchMessage: String?
    let retrySearch: (() -> Void)?

    init(station: FuelStation, userLocation: CLLocation?, visibleFuelType: FuelType? = nil,
         retainedSearchMessage: String? = nil, retrySearch: (() -> Void)? = nil) {
        self.station = station
        self.userLocation = userLocation
        self.visibleFuelType = visibleFuelType
        self.retainedSearchMessage = retainedSearchMessage
        self.retrySearch = retrySearch
    }

    private var displayedPrices: [FuelPrice] {
        guard let visibleFuelType else { return station.prices }
        return station.prices.filter { $0.fuelType == visibleFuelType }
    }

    private var priceRowLayout: AnyLayout {
        if dynamicTypeSize.isAccessibilitySize {
            AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
        } else {
            AnyLayout(HStackLayout(spacing: 8))
        }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                if let retainedSearchMessage {
                    VStack(alignment: .leading, spacing: 8) {
                        Label("Station update incomplete", systemImage: "exclamationmark.triangle")
                            .font(.headline)
                        Text(retainedSearchMessage)
                            .font(.subheadline)
                        if let retrySearch {
                            Button("Retry station update", action: retrySearch)
                                .buttonStyle(.bordered)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding()
                    .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 12))
                    .accessibilityElement(children: .contain)
                }

                // Map
                Map {
                    Marker(station.name, coordinate: station.coordinate)
                        .tint(.green)
                }
                .frame(height: 200)
                .cornerRadius(12)

                // Station header
                VStack(alignment: .leading, spacing: 4) {
                    Text(station.name)
                        .font(.title2.bold())
                    Text(station.brand)
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                    if !station.address.isEmpty {
                        Text(station.address)
                            .font(.subheadline)
                            .foregroundColor(.secondary)
                    }
                    if !station.postcode.isEmpty {
                        Text(station.postcode)
                            .font(.subheadline)
                            .foregroundColor(.secondary)
                    }
                    if let location = userLocation {
                        Label(station.distanceText(from: location), systemImage: "car.fill")
                            .font(.subheadline)
                            .foregroundColor(.blue)
                            .padding(.top, 2)
                    }
                }

                Divider()

                // All fuel prices
                Text("Fuel Prices")
                    .font(.headline)

                if displayedPrices.isEmpty {
                    Text(visibleFuelType.map { "No reported prices for \($0.rawValue). Fuel availability is unknown." }
                         ?? "No reported prices. Fuel availability is unknown.")
                        .foregroundColor(.secondary)
                }
                ForEach(displayedPrices) { price in
                    priceRowLayout {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(price.fuelType.rawValue)
                                .font(.body.weight(.medium))
                            Text("per litre")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }

                        if !dynamicTypeSize.isAccessibilitySize {
                            Spacer(minLength: 0)
                        }

                        // A price feed does not confirm fuel stock.
                        Text(price.inStock == nil ? "Stock unknown" : (price.inStock == true ? "In stock" : "Out of stock"))
                            .font(.footnote)
                            .foregroundColor(.secondary)

                        Text(price.formattedPrice)
                            .font(.title2.bold())
                            .foregroundColor(.primary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, 8)
                    .padding(.horizontal, 12)
                    .background(Color(.systemGray6))
                    .cornerRadius(10)
                }

                // Last updated
                HStack {
                    Image(systemName: "clock")
                    Text("Station listing retrieved: \(station.lastUpdated.formatted(.relative(presentation: .named)))")
                }
                .font(.caption)
                .foregroundColor(.secondary)

                Divider()

                // Directions button
                Button {
                    openInMaps()
                } label: {
                    Label(retainedSearchMessage == nil ? "Get Directions" : "Directions to previous station", systemImage: "arrow.triangle.turn.up.right.diamond.fill")
                        .font(.headline)
                        .frame(maxWidth: .infinity)
                        .padding()
                        .background(Color.blue)
                        .foregroundColor(.white)
                        .cornerRadius(12)
                }
            }
            .padding()
        }
        .navigationTitle("Station Details")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func openInMaps() {
        let placemark = MKPlacemark(coordinate: station.coordinate)
        let mapItem = MKMapItem(placemark: placemark)
        mapItem.name = station.name
        mapItem.openInMaps(launchOptions: [MKLaunchOptionsDirectionsModeKey: MKLaunchOptionsDirectionsModeDriving])
    }
}
