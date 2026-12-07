import SwiftUI
import CoreLocation

struct StationRowView: View {
    let station: FuelStation
    let fuelType: FuelType
    let userLocation: CLLocation?
    let rank: Int?
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @ScaledMetric(relativeTo: .subheadline) private var rankSize: CGFloat = 32

    var body: some View {
        let layout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
            : AnyLayout(HStackLayout(spacing: 12))
        layout {
            // Only reported prices have a cheapest-price rank.
            if let rank {
                ZStack {
                    Circle()
                        .fill(rankColor)
                        .frame(width: rankSize, height: rankSize)
                        .accessibilityHidden(true)
                    Text("\(rank)")
                        .font(.subheadline.bold())
                        .foregroundColor(.white)
                        .accessibilityLabel("Reported price rank \(rank)")
                }
            } else {
                Image(systemName: "mappin.circle")
                    .font(.title2)
                    .foregroundColor(.secondary)
                    .frame(width: rankSize, height: rankSize)
                    .accessibilityHidden(true)
            }

            // Station info
            VStack(alignment: .leading, spacing: 4) {
                Text(station.name)
                    .font(.headline)
                    .fixedSize(horizontal: false, vertical: true)

                Text(station.brand)
                    .font(.subheadline)
                    .foregroundColor(.secondary)

                if let location = userLocation {
                    Text(station.distanceText(from: location))
                        .font(.footnote)
                        .foregroundColor(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            // Price and stock
            VStack(alignment: dynamicTypeSize.isAccessibilitySize ? .leading : .trailing, spacing: 4) {
                if let price = station.price(for: fuelType) {
                    Text(price.formattedPrice)
                        .font(.title2.bold())
                        .foregroundColor((rank ?? Int.max) <= 3 ? .green : .primary)

                    Text(price.inStock == nil ? "Stock unknown" : (price.inStock == true ? "In stock" : "Out of stock"))
                        .font(.footnote)
                        .foregroundColor(.secondary)
                } else {
                    Text("Price unavailable")
                        .font(.headline)
                        .foregroundColor(.secondary)
                }
            }
        }
        .padding(.vertical, 8)
    }

    private var rankColor: Color {
        switch rank ?? 0 {
        case 1: return .green
        case 2: return .green.opacity(0.7)
        case 3: return .orange
        default: return .gray
        }
    }
}
