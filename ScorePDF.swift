import AppKit
import PDFKit
import SwiftUI

struct ScoreMeasure: Equatable {
    let movement: Int
    let measure: Int
}

struct ScorePDF: NSViewRepresentable {
    let url: URL
    let movements: [Movement]
    let currentMovement: Int
    let currentPart: Part?
    let highlight: ScoreMeasure?
    let play: (ScoreMeasure) -> Void

    func makeNSView(context: Context) -> MeasurePDFView {
        let view = MeasurePDFView()
        view.displayMode = .singlePageContinuous
        view.displayBox = .cropBox
        view.document = PDFDocument(url: url)
        view.autoScales = true
        return view
    }

    func updateNSView(_ view: MeasurePDFView, context: Context) {
        view.movements = movements
        view.currentMovement = currentMovement
        view.currentPart = currentPart
        view.play = play
        view.showMeasure(highlight)
    }
}

final class MeasurePDFView: PDFView {
    var movements = [Movement]()
    var currentMovement = 0
    var currentPart: Part?
    var play: ((ScoreMeasure) -> Void)?
    private var highlighted: ScoreMeasure?
    private var highlightAnnotation: PDFAnnotation?
    private var mouseMonitor: Any?
    private var pressedMeasure: (target: ScoreMeasure, point: CGPoint)?

    private func part(for movement: Movement) -> Part? {
        if movement.id == currentMovement { return currentPart }
        return movement.score.parts.first { $0.name.localizedCaseInsensitiveContains("cello") }
            ?? movement.score.parts.first
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let mouseMonitor { NSEvent.removeMonitor(mouseMonitor) }
        pressedMeasure = nil
        mouseMonitor = nil
        guard window != nil else { return }
        // PDFKit's page view handles mouse events before parent click recognizers see them.
        mouseMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .leftMouseUp]) { [weak self] event in
            guard let self else { return event }
            return self.handleMeasureClick(event)
        }
    }

    deinit {
        if let mouseMonitor { NSEvent.removeMonitor(mouseMonitor) }
    }

    private func handleMeasureClick(_ event: NSEvent) -> NSEvent? {
        guard let window, event.window === window else { return event }
        let point = convert(event.locationInWindow, from: nil)
        if event.type == .leftMouseDown {
            pressedMeasure = nil
            guard bounds.contains(point), let target = target(at: point) else { return event }
            pressedMeasure = (target, point)
            return nil
        }
        guard let press = pressedMeasure else { return event }
        pressedMeasure = nil
        if hypot(point.x - press.point.x, point.y - press.point.y) <= 4, target(at: point) == press.target {
            play?(press.target)
        }
        return nil
    }

    private func target(at point: CGPoint) -> ScoreMeasure? {
        guard let page = page(for: point, nearest: false),
              let index = document?.index(for: page) else { return nil }
        return measure(at: convert(point, to: page), on: page, pageIndex: index)
    }

    func measure(at point: CGPoint, on page: PDFPage, pageIndex: Int) -> ScoreMeasure? {
        for movement in movements {
            guard let part = part(for: movement), part.measures.count == movement.measureRegions.count else { continue }
            for (index, region) in movement.measureRegions.enumerated() {
                guard let region, region.pageIndex == pageIndex, part.measures[index].isPlayable,
                      let bounds = pageBounds(for: region, on: page), bounds.contains(point) else { continue }
                return ScoreMeasure(movement: movement.id, measure: index)
            }
        }
        return nil
    }

    func showMeasure(_ target: ScoreMeasure?) {
        guard target != highlighted else { return }
        highlighted = target
        if let previous = highlightAnnotation { previous.page?.removeAnnotation(previous) }
        highlightAnnotation = nil
        guard let target, let movement = movements.first(where: { $0.id == target.movement }),
              let part = part(for: movement), part.measures.count == movement.measureRegions.count,
              movement.measureRegions.indices.contains(target.measure), let region = movement.measureRegions[target.measure],
              let page = document?.page(at: region.pageIndex), let bounds = pageBounds(for: region, on: page) else { return }
        let annotation = PDFAnnotation(bounds: bounds, forType: .square, withProperties: nil)
        annotation.interiorColor = NSColor.controlAccentColor.withAlphaComponent(0.19)
        annotation.color = NSColor.controlAccentColor.withAlphaComponent(0.85)
        let border = PDFBorder()
        border.lineWidth = 1.5
        annotation.border = border
        annotation.shouldPrint = false
        page.addAnnotation(annotation)
        highlightAnnotation = annotation
        go(to: bounds, on: page)
    }

    private func pageBounds(for region: PDFMeasureRegion, on page: PDFPage) -> CGRect? {
        guard let reference = page.pageRef else { return nil }
        let transform = reference.getDrawingTransform(.cropBox, rect: CGRect(x: 0, y: 0, width: 1, height: 1),
                                                     rotate: 0, preserveAspectRatio: false)
        return region.bounds.applying(transform.inverted())
    }
}
