import DoddyCore
import Foundation
import MapKit

/// find_places near the user (1 Dec 2026, `NearbyPlaces` in DoddyCore): one Apple Maps search for the person's words
/// around where they are, straight from this iPhone to Apple. Apple gets the words and an area about `NearbyPlaces.searchMeters`
/// wide centred on the position rounded to about 1 km (`WhereAmI.round`); the exact position stays here, for the
/// distances DoddyCore works out. Nothing goes to Doddy's server, nothing is logged or kept.
extension PlaceLocation {
    /// Apple Maps' places for `query` around `here`, as plain values; empty when it found none.
    func nearbyPlaces(_ query: String, around here: LocationFix) async throws -> [AppleMapsPlace] {
        let request = MKLocalSearch.Request()
        request.naturalLanguageQuery = query
        request.resultTypes = .pointOfInterest
        request.region = MKCoordinateRegion(
            center: CLLocationCoordinate2D(latitude: WhereAmI.round(here.latitude), longitude: WhereAmI.round(here.longitude)),
            latitudinalMeters: NearbyPlaces.searchMeters, longitudinalMeters: NearbyPlaces.searchMeters)
        let response: MKLocalSearch.Response
        do {
            response = try await MKLocalSearch(request: request).start()
        } catch {
            if (error as? MKError)?.code == .placemarkNotFound { return [] }
            throw error
        }
        return response.mapItems.prefix(15).map { item in
            let coordinate = item.placemark.coordinate
            return AppleMapsPlace(
                name: item.name ?? "", address: item.placemark.title ?? "",
                latitude: coordinate.latitude, longitude: coordinate.longitude, phone: item.phoneNumber)
        }
    }
}
