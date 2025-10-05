//
//  ContentView.swift
//  Sentry
//
//  Created by Adon Omeri on 30/9/2025.
//

import CoreML
import MapKit
import SwiftUI

/// Dedicated actor for background data generation
actor DataGenerationActor {
	private var isCancelled = false

	func cancelGeneration() {
		isCancelled = true
	}

	func resetCancellation() {
		isCancelled = false
	}

	func generateRecords(
		coordinates: [Coord],
		options: SyntheticOptions,
		progressCallback: @MainActor @Sendable (Double) -> Void
	) async -> [NDVILSTRecord] {
		await resetCancellation()

		let batchSize = 800 // Even larger batches to further reduce UI updates
		let total = coordinates.count
		var allRecords: [NDVILSTRecord] = []
		allRecords.reserveCapacity(total)

		for i in stride(from: 0, to: total, by: batchSize) {
			if isCancelled { break }

			let endIndex = min(i + batchSize, total)
			let batch = Array(coordinates[i ..< endIndex])

			// Generate batch - this happens on the actor's isolated queue
			let batchRecords = synthesizeRecords(for: batch, options: options)
			allRecords.append(contentsOf: batchRecords)

			// Only update progress at significant intervals to prevent UI hanging
			if i % (batchSize * 10) == 0 || endIndex == total {
				let progress = Double(endIndex) / Double(total)
				await progressCallback(progress)
			}

			// More aggressive yielding strategy for better responsiveness
			if i % (batchSize * 5) == 0 {
				try? await Task.sleep(nanoseconds: 1_000_000) // 1ms pause to allow UI updates
				await Task.yield()
			}
		}

		return isCancelled ? [] : allRecords
	}

	func calculateFireProbabilities(for records: [NDVILSTRecord]) async -> (avg: Double, max: Double, count: Int) {
		let probs = records.map { predictFireProbabilitySafe(for: $0) }
		let count = max(1, probs.count)
		let avg = probs.reduce(0, +) / Double(count)
		let maxP = probs.max() ?? 0.0

		return (avg: avg, max: maxP, count: count)
	}
}

struct Location: Identifiable {
	let id = UUID()
	var name: String
	var coordinate: CLLocationCoordinate2D
}

struct ContentView: View {
	@Environment(\.horizontalSizeClass) private var hSize
	@Environment(\.verticalSizeClass) private var vSize

	var useNavSplitView: Bool {
		#if os(macOS) || os(visionOS)
			return true
		#else
			switch UIDevice.current.userInterfaceIdiom {
			case .pad:
				return hSize == .regular
			case .phone:
				return false
			default:
				return false
			}
		#endif
	}

	@State var isSheetPresented = true
	@State var position: MapCameraPosition = .userLocation(fallback: .automatic)
	@Namespace var mapScope
	@State var locations: [Location] = []

	// Rectangle corners
	@State var selectedCorners: (topLeft: CLLocationCoordinate2D?, bottomRight: CLLocationCoordinate2D?) = (nil, nil)
	@State private var currentDetent: PresentationDetent = .height(100)

	// ---------- Records and spacing used by the synthetic generator ----------
	@State private var records: [NDVILSTRecord] = []
	private let spacingMeters: Double = 500.0
	@State private var generationProgress: Double = 0.0
	@State private var totalRecordsToGenerate: Int = 0
	// ------------------------------------------------------------------------

	var normalizedCorners: (topLeft: CLLocationCoordinate2D, bottomRight: CLLocationCoordinate2D)? {
		guard let tl = selectedCorners.topLeft, let br = selectedCorners.bottomRight else {
			return nil
		}
		let top = max(tl.latitude, br.latitude)
		let bottom = min(tl.latitude, br.latitude)
		let left = min(tl.longitude, br.longitude)
		let right = max(tl.longitude, br.longitude)

		return (
			topLeft: CLLocationCoordinate2D(latitude: top, longitude: left),
			bottomRight: CLLocationCoordinate2D(latitude: bottom, longitude: right)
		)
	}

	@State var firePrediction: String = "Unknown"

	@State private var dataGenerator = DataGenerationActor()
	@State private var generationTask: Task<Void, Never>? = nil
	@State private var isRunning: Bool = false

	// New state variables for cell limit alert
	@State private var showingTooManyCellsAlert = false
	@State private var estimatedCellCount = 0
	private let maxAllowedCells = 500

	var body: some View {
		Group {
			if useNavSplitView {
				NavigationSplitView {
					sideView
						.navigationSplitViewColumnWidth(min: 230, ideal: 350, max: 500)
				} detail: {
					mapView
				}
			} else {
				ZStack(alignment: .bottom) {
					mapView
						.sheet(isPresented: $isSheetPresented) {
							sideView
								.ignoresSafeArea()
								.presentationDetents(
									[
										.height(100),
										.fraction(0.2),
										.fraction(0.35),
										.medium,
									],
									selection: $currentDetent
								)
								.presentationBackgroundInteraction(.enabled)
								.presentationDragIndicator(.visible)
								.interactiveDismissDisabled(true) // Ensure it cannot be dismissed
						}
				}
			}
		}
	}

	var mapView: some View {
		NavigationStack {
			if isRunning {
				// Completely replace map with loading view
				loadingView
			} else {
				actualMapView
			}
		}
	}

	private var loadingView: some View {
		GeometryReader { geometry in
			ZStack {
				// Earth-like gradient background - fixed to ensure it shows
				LinearGradient(
					colors: [
						Color(red: 0.1, green: 0.4, blue: 0.8), // Deep blue for oceans
						Color(red: 0.2, green: 0.5, blue: 0.85), // Light blue for shallow water
						Color(red: 0.25, green: 0.6, blue: 0.3), // Green for vegetation
						Color(red: 0.45, green: 0.35, blue: 0.2), // Brown for land
					],
					startPoint: .bottom,
					endPoint: .top
				)
				.frame(width: geometry.size.width, height: geometry.size.height)
				.edgesIgnoringSafeArea(.all)

				// Subtle texture overlay
				Color.black.opacity(0.05)
					.edgesIgnoringSafeArea(.all)

				// Content container with frosted glass effect
				RoundedRectangle(cornerRadius: 20)
					.fill(.ultraThinMaterial)
					.frame(maxWidth: min(400, geometry.size.width - 40), maxHeight: 400)
					.shadow(radius: 10)

				// Content
				VStack(spacing: 32) {
					Gauge(value: generationProgress, in: 0 ... 1) {
						Text("Generating Data")
					} currentValueLabel: {
						Text("\(Int(generationProgress * 100))%")
							.font(.caption)
							.fontWeight(.medium)
					}
					.gaugeStyle(.accessoryCircular)
					.scaleEffect(2.5)
					.tint(.green)

					VStack(spacing: 12) {
						Text("Processing Satellite Data")
							.font(.title2)
							.fontWeight(.semibold)

						Text("Generating \(totalRecordsToGenerate) data points")
							.font(.subheadline)
							.foregroundStyle(.secondary)

						if generationProgress > 0 {
							Text("Progress: \(Int(generationProgress * 100))%")
								.font(.caption)
								.foregroundStyle(.secondary)
								.monospacedDigit()
						}
					}

					Button("Cancel Generation") {
						cancelGeneration()
					}
					.buttonStyle(.borderedProminent)
					.tint(.orange)
					.controlSize(.large)
				}
				.padding(40)
			}
		}
		.edgesIgnoringSafeArea(.all)
	}

	private var actualMapView: some View {
		MapReader { proxy in
			Map(
				position: $position,
				interactionModes: [.pan, .zoom],
				scope: mapScope
			) {
				UserAnnotation()

				ForEach(records, id: \.coordinate) { rec in
					let center = CLLocationCoordinate2D(latitude: rec.coordinate.lat, longitude: rec.coordinate.lon)
					let polygonCoords = tilePolygonCoordinates(center: center, spacingMeters: spacingMeters)

					MapPolygon(coordinates: polygonCoords)
						.foregroundStyle(Color(hue: 0.33 * Double((rec.ndvi + 1.0) / 2.0), saturation: 0.8, brightness: 0.9).opacity(0.6))

					// Only show annotations for small datasets to improve performance
					if records.count <= 200 {
						Annotation("", coordinate: center) {
							Text(String(format: "%.2f", rec.ndvi))
								.font(.caption2)
								.fontWeight(.medium)
								.padding(1)
								.background(.thinMaterial)
								.clipShape(RoundedRectangle(cornerRadius: 3))
						}
						.annotationTitles(.hidden)
					}
				}

				// Draw selection rectangle when corners are defined and no records are displayed
				if let corners = normalizedCorners, records.isEmpty {
					let path: [CLLocationCoordinate2D] = [
						corners.topLeft,
						CLLocationCoordinate2D(latitude: corners.topLeft.latitude, longitude: corners.bottomRight.longitude),
						corners.bottomRight,
						CLLocationCoordinate2D(latitude: corners.bottomRight.latitude, longitude: corners.topLeft.longitude),
					]

					MapPolygon(coordinates: path)
						.foregroundStyle(.orange.opacity(0.2))
				}

				// Show corner annotations for selected rectangle
				if let topLeft = selectedCorners.topLeft {
					Annotation("Top Left", coordinate: topLeft) {
						Image(systemName: "mappin.circle.fill")
							.foregroundStyle(.orange)
							.background(.white, in: .circle)
					}
					.annotationTitles(.hidden)
				}
				if let bottomRight = selectedCorners.bottomRight {
					Annotation("Bottom Right", coordinate: bottomRight) {
						Image(systemName: "mappin.circle.fill")
							.foregroundStyle(.orange)
							.background(.white, in: .circle)
					}
					.annotationTitles(.hidden)
				}
			}
			.onTapGesture(coordinateSpace: .local) { location in
				if let coordinate = proxy.convert(location, from: .local) {
					if selectedCorners.topLeft == nil {
						selectedCorners.topLeft = coordinate
					} else if selectedCorners.bottomRight == nil {
						selectedCorners.bottomRight = coordinate
						// Calculate estimated cells after both corners are selected
						estimatedCellCount = estimateCellCount()
					} else {
						selectedCorners = (coordinate, nil)
					}
				}
			}

		}
		.toolbarBackground(.clear)
		.navigationTitle("")
		.toolbar {
			ToolbarItem(placement: .confirmationAction) {

					Button {
						isSheetPresented.toggle()
					} label: {
						Label("Show Options", systemImage: "rectangle.stack")
							.font(.headline)
					}
					.padding(.bottom, 8)
					.transition(.move(edge: .bottom))

			}

			ToolbarItem(placement: .navigation) {
				Button {} label: {
					Label("Settings", systemImage: "gear")
				}
			}
		}
		.mapControlVisibility(.visible)
		.mapStyle(
			.hybrid(
				elevation: .realistic,
				pointsOfInterest: .including([]),
				showsTraffic: false
			)
		)
		.mapControls {
			Spacer()

			MapUserLocationButton()
			MapCompass()
			MapScaleView()

			#if os(macOS)
				MapZoomStepper()
			#endif
		}
		.alert("Too Many Data Points", isPresented: $showingTooManyCellsAlert) {
			Button("Cancel", role: .cancel) {}

			Button("Resize and Continue") {
				resizeSelectionToFitLimit()
				// Run the generation with the resized selection
				withAnimation(.spring(response: 0.45, dampingFraction: 0.8)) { isRunning = true }
				generateValuesOnThread(seed: 42, date: Date())
			}
		} message: {
			Text("Your selection would generate approximately \(estimatedCellCount) data points, which exceeds the limit of \(maxAllowedCells). The area can be automatically resized to fit the limit.")
		}
	}

	var sideView: some View {
		List {
			// Instruction area
			Group {
				if selectedCorners.topLeft == nil {
					Label("Tap the first corner of the rectangle", systemImage: "circle.grid.cross.left.filled")
				} else if selectedCorners.bottomRight == nil {
					Label("Tap the opposite corner of the rectangle", systemImage: "circle.grid.cross.right.filled")
				} else {
					Label("Rectangle defined. Run to synthesize NDVI and predict fire.", systemImage: "checkmark.circle")
				}
			}
			.font(.callout)
			.listRowBackground(Color.clear)
			.listRowSeparator(.hidden)

			Button {
				if isRunning {
					cancelGeneration()
				} else {
					estimatedCellCount = estimateCellCount()
					if estimatedCellCount > maxAllowedCells {
						showingTooManyCellsAlert = true
					} else {
						withAnimation(.spring(response: 0.45, dampingFraction: 0.8)) { isRunning = true }
						generateValuesOnThread(seed: 42, date: Date())
					}
				}
			} label: {
				if isRunning { ProgressView().progressViewStyle(.circular) }
				Text(isRunning ? "Cancel" : "Run Prediction")
					.fontWeight(.semibold)
			}
			.buttonSizing(.flexible)
			.buttonStyle(.glassProminent)
			.listRowBackground(Color.clear)
			.listRowSeparator(.hidden)

			if let _ = normalizedCorners, !isRunning {
				HStack {
					Text("Estimated data points:")
						.font(.caption)
						.foregroundStyle(.secondary)
					Text("\(estimatedCellCount)")
						.font(.caption)
						.fontWeight(.medium)
						.foregroundStyle(estimatedCellCount > maxAllowedCells ? .red : .primary)
				}
				.listRowBackground(Color.clear)
				.listRowSeparator(.hidden)

				if estimatedCellCount > maxAllowedCells {
					Text("Selection exceeds the \(maxAllowedCells) point limit")
						.font(.caption)
						.foregroundStyle(.red)
						.listRowBackground(Color.clear)
						.listRowSeparator(.hidden)
				}
			}

			if !isRunning {
				HStack {
					Text("Points:")
						.font(.caption)
						.foregroundStyle(.secondary)
					Text("\(records.count)")
						.font(.headline)
				}
				.listRowBackground(Color.clear)
				.listRowSeparator(.hidden)

				if !firePrediction.isEmpty {
					Text(firePrediction)
						.font(.body)
						.padding(8)
						.transition(.opacity)
						.listRowBackground(Color.clear)
						.listRowSeparator(.hidden)
				}

				if !records.isEmpty {
					Section("Sample Data") {
						VStack(alignment: .leading, spacing: 6) {
							ForEach(Array(records.prefix(4)), id: \.coordinate) { r in
								Text(String(format: "NDVI %.2f  LST %.1f°C", r.ndvi, r.lstC))
									.font(.caption2)
									.monospacedDigit()
							}
						}
						.padding(.vertical, 4)
					}
					.listRowBackground(Color.clear)
					.listRowSeparator(.hidden)
				}
			} else {
				Text("Processing in background...")
					.font(.caption)
					.foregroundStyle(.secondary)
					.listRowBackground(Color.clear)
					.listRowSeparator(.hidden)

				HStack {
					Text("Progress:")
						.font(.caption)
						.foregroundStyle(.secondary)
					Text("\(Int(generationProgress * 100))%")
						.font(.headline)
						.monospacedDigit()
				}
				.listRowBackground(Color.clear)
				.listRowSeparator(.hidden)
			}
		}
		.scrollContentBackground(.hidden)
		.background(.clear)
		.listStyle(.sidebar)
	}

	/// Calculate estimated cell count from the selected area
	private func estimateCellCount() -> Int {
		guard let corners = normalizedCorners else { return 0 }

		// Calculate the rough area dimensions
		let latDiff = abs(corners.topLeft.latitude - corners.bottomRight.latitude)
		let lonDiff = abs(corners.topLeft.longitude - corners.bottomRight.longitude)

		// Convert to meters (approximate)
		let heightMeters = latDiff * 111_320 // 1 degree ≈ 111.32 km
		let widthMeters = lonDiff * 111_320 * cos((corners.topLeft.latitude + corners.bottomRight.latitude) / 2 * .pi / 180.0)

		// Calculate number of cells in each direction
		let cellsHeight = Int(ceil(heightMeters / spacingMeters))
		let cellsWidth = Int(ceil(widthMeters / spacingMeters))

		return cellsHeight * cellsWidth
	}

	/// Resize the selection to fit the maximum cell limit
	private func resizeSelectionToFitLimit() {
		guard let corners = normalizedCorners, estimatedCellCount > maxAllowedCells else { return }

		// Calculate the scaling factor needed
		let scaleFactor = sqrt(Double(maxAllowedCells) / Double(estimatedCellCount))

		// Calculate center point of current selection
		let centerLat = (corners.topLeft.latitude + corners.bottomRight.latitude) / 2
		let centerLon = (corners.topLeft.longitude + corners.bottomRight.longitude) / 2

		// Calculate the current dimensions
		let latSpan = corners.topLeft.latitude - corners.bottomRight.latitude
		let lonSpan = corners.bottomRight.longitude - corners.topLeft.longitude

		// Calculate new dimensions
		let newLatSpan = latSpan * scaleFactor
		let newLonSpan = lonSpan * scaleFactor

		// Create new corners
		let newTopLeft = CLLocationCoordinate2D(
			latitude: centerLat + (newLatSpan / 2),
			longitude: centerLon - (newLonSpan / 2)
		)

		let newBottomRight = CLLocationCoordinate2D(
			latitude: centerLat - (newLatSpan / 2),
			longitude: centerLon + (newLonSpan / 2)
		)

		// Update the selection corners
		selectedCorners = (newTopLeft, newBottomRight)

		// Update the estimated count
		estimatedCellCount = estimateCellCount()
	}

	// Cached values for polygon calculation
	private var cachedLatHalfDeg: Double?
	private var cachedLonHalfDegAtLat: [Double: Double] = [:]

	/// Tile polygon helper for rendering
	private func tilePolygonCoordinates(center: CLLocationCoordinate2D, spacingMeters: Double) -> [CLLocationCoordinate2D] {
		let latHalfDeg = (spacingMeters / 111_320.0) / 2.0
		let metersPerDegLon = 111_320.0 * cos(center.latitude * .pi / 180.0)
		let lonHalfDeg = (spacingMeters / max(metersPerDegLon, 0.000_001)) / 2.0

		return [
			CLLocationCoordinate2D(latitude: center.latitude + latHalfDeg, longitude: center.longitude - lonHalfDeg),
			CLLocationCoordinate2D(latitude: center.latitude + latHalfDeg, longitude: center.longitude + lonHalfDeg),
			CLLocationCoordinate2D(latitude: center.latitude - latHalfDeg, longitude: center.longitude + lonHalfDeg),
			CLLocationCoordinate2D(latitude: center.latitude - latHalfDeg, longitude: center.longitude - lonHalfDeg),
		]
	}

	/// Actor-based generation for true background processing
	func generateValuesOnThread(seed: UInt64 = 42, date: Date = Date()) {
		// Cancel any running generation
		cancelGeneration()

		// Build options
		var opts = SyntheticOptions()
		opts.seed = seed
		opts.date = date

		// Get coordinate list (with limit)
		let coordsList: [Coord]
		if let c = normalizedCorners {
			coordsList = generateGrid(
				minLat: c.bottomRight.latitude,
				maxLat: c.topLeft.latitude,
				minLon: c.topLeft.longitude,
				maxLon: c.bottomRight.longitude,
				spacingMeters: spacingMeters
			)
		} else {
			// Fallback small sample area
			coordsList = generateGrid(
				minLat: 37.33,
				maxLat: 37.34,
				minLon: -122.04,
				maxLon: -122.02,
				spacingMeters: spacingMeters
			)
		}

		// Limit to max allowed cells
		let limitedCoords = coordsList.count > maxAllowedCells
			? Array(coordsList.prefix(maxAllowedCells))
			: coordsList

		// Clear old records and set up progress tracking
		records.removeAll()
		totalRecordsToGenerate = limitedCoords.count
		generationProgress = 0.0

		// Start actor-based generation with high priority
		generationTask = Task(priority: .userInitiated) {
			// First show loading UI before starting heavy computation
			try? await Task.sleep(nanoseconds: 100_000_000) // 0.1s to ensure UI updates

			let generatedRecords = await dataGenerator.generateRecords(
				coordinates: limitedCoords,
				options: opts
			) { @MainActor progress in
				// Only update progress, don't trigger other UI changes
				// Use minimal animation to prevent UI pressure
				withAnimation(.linear(duration: 0.1)) {
					self.generationProgress = progress
				}
			}

			// Check if task was cancelled before updating UI
			guard !Task.isCancelled else {
				await MainActor.run {
					self.isRunning = false
					self.generationTask = nil
					self.generationProgress = 0.0
				}
				return
			}

			// First update UI elements that need immediate updates
			await MainActor.run {
				if !generatedRecords.isEmpty {
					self.records = generatedRecords
					self.generationProgress = 1.0
				}
			}

			// Create a separate delay before dismissing the loading screen
			try? await Task.sleep(nanoseconds: 300_000_000) // 0.3s delay

			// Then update UI elements after the delay
			if !Task.isCancelled {
				await MainActor.run {
					self.isRunning = false
					self.generationTask = nil
				}

				// Calculate fire probabilities if records were generated
				if !generatedRecords.isEmpty {
					await MainActor.run {
						self.calculateFire()
					}
				}
			}
		}
	}

	/// Cancel an in-progress generation
	func cancelGeneration() {
		generationTask?.cancel()
		Task {
			await dataGenerator.cancelGeneration()
		}
		isRunning = false
		generationTask = nil
		generationProgress = 0.0
		totalRecordsToGenerate = 0
	}

	/// Synchronous generation for immediate use
	func generateValues(seed: UInt64 = 42, date: Date = Date()) {
		var opts = SyntheticOptions()
		opts.seed = seed
		opts.date = date

		if let c = normalizedCorners {
			records = synthesizeRecordsFromBBox(
				minLat: c.bottomRight.latitude,
				maxLat: c.topLeft.latitude,
				minLon: c.topLeft.longitude,
				maxLon: c.bottomRight.longitude,
				spacingMeters: spacingMeters,
				options: opts
			)
		} else {
			records = synthesizeRecordsFromBBox(
				minLat: 37.33,
				maxLat: 37.34,
				minLon: -122.04,
				maxLon: -122.02,
				spacingMeters: spacingMeters,
				options: opts
			)
		}
	}

	func calculateFire() {
		guard !records.isEmpty else { return }

		// Calculate fire probabilities using actor for true background processing
		Task(priority: .userInitiated) {
			let fireStats = await dataGenerator.calculateFireProbabilities(for: records)

			await MainActor.run {
				let pStr = String(format: "%.2f", fireStats.avg)
				let maxStr = String(format: "%.2f", fireStats.max)
				self.firePrediction = "Avg fire prob: \(pStr) • Max: \(maxStr) • Points: \(fireStats.count)"

				// Clear prediction after delay
				Task {
					try? await Task.sleep(nanoseconds: 8_000_000_000) // 8 seconds
					await MainActor.run {
						self.firePrediction = ""
					}
				}
			}
		}
	}
}

#Preview {
	ContentView()
}

struct CornerPair: Equatable {
	let topLeft: CLLocationCoordinate2D?
	let bottomRight: CLLocationCoordinate2D?

	static func == (lhs: CornerPair, rhs: CornerPair) -> Bool {
		lhs.topLeft?.latitude == rhs.topLeft?.latitude &&
			lhs.topLeft?.longitude == rhs.topLeft?.longitude &&
			lhs.bottomRight?.latitude == rhs.bottomRight?.latitude &&
			lhs.bottomRight?.longitude == rhs.bottomRight?.longitude
	}
}
