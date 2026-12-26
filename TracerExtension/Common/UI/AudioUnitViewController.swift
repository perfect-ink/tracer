import Combine
import CoreAudioKit
import os
import SwiftUI

private let log = Logger(subsystem: "com.tracer.Tracer.TracerExtension", category: "AudioUnitViewController")

@MainActor
public class AudioUnitViewController: AUViewController, AUAudioUnitFactory {
    var audioUnit: AUAudioUnit?

    var hostingController: HostingController<TracerMainView>?

    private var observation: NSKeyValueObservation?
    private lazy var windowSizer = WindowSizer(controller: self)

    deinit {
    }

    public override func viewDidLoad() {
        super.viewDidLoad()
        // Hosts may resize from here.
        preferredContentSize = windowSizer.size

        // Accessing the `audioUnit` parameter prompts the AU to be created via createAudioUnit(with:)
        guard let audioUnit = self.audioUnit else {
            return
        }
        configureSwiftUIView(audioUnit: audioUnit)
    }

    nonisolated public func createAudioUnit(with componentDescription: AudioComponentDescription) throws -> AUAudioUnit {
        return try DispatchQueue.main.sync {

            audioUnit = try TracerAudioUnit(componentDescription: componentDescription, options: [])

            guard let audioUnit = self.audioUnit as? TracerAudioUnit else {
                log.error("Unable to create TracerAudioUnit")
                return audioUnit!
            }

            defer {
                // Configure the SwiftUI view after creating the AU, instead of in viewDidLoad,
                // so that the parameter tree is set up before we build our @AUParameterUI properties
                DispatchQueue.main.async {
                    self.configureSwiftUIView(audioUnit: audioUnit)
                }
            }

            audioUnit.setupParameterTree(TracerParameterSpecs.createAUParameterTree())

            self.observation = audioUnit.observe(\.allParameterValues, options: [.new]) { object, change in
                guard let tree = audioUnit.parameterTree else { return }

                // This insures the Audio Unit gets initial values from the host.
                for param in tree.allParameters { param.value = param.value }
            }

            guard audioUnit.parameterTree != nil else {
                log.error("Unable to access AU ParameterTree")
                return audioUnit
            }

            return audioUnit
        }
    }

    private func configureSwiftUIView(audioUnit: AUAudioUnit) {
        if let host = hostingController {
            host.removeFromParent()
            host.view.removeFromSuperview()
        }

        guard let observableParameterTree = audioUnit.observableParameterTree,
              let rawParameterTree = audioUnit.parameterTree,
              let tracerUnit = audioUnit as? TracerAudioUnit else {
            return
        }
        let content = TracerMainView(parameterTree: observableParameterTree, rawParameterTree: rawParameterTree,
                                     editor: tracerUnit.editor, windowSizer: windowSizer)
        let host = HostingController(rootView: content)
        self.addChild(host)
        hostingController = host
        attach(host)
    }

    /*
     The SwiftUI view leaves the window before the host takes ours away, and
     comes back when ours is shown again. If it stays while the host detaches
     our view, AppKit fails on SwiftUI's focusable views (the piano roll and
     the knobs), drops the connection to the host, and the plugin's window is
     blank every time it's reopened.
     */
    public override func viewWillDisappear() {
        super.viewWillDisappear()
        windowSizer.windowWillClose()
        // Let go of the keyboard first. SwiftUI would otherwise think the roll
        // still has it when the view returns, and ignore the click that asks for it.
        view.window?.makeFirstResponder(nil)
        hostingController?.view.removeFromSuperview()
    }

    public override func viewWillAppear() {
        super.viewWillAppear()
        windowSizer.windowWillOpen()
        if let host = hostingController, host.view.superview == nil {
            attach(host)
        }
    }

    public override func viewDidAppear() {
        super.viewDidAppear()
        // The extension's own process is never the active app, so without this
        // tooltips don't show inside a host.
        view.window?.allowsToolTipsWhenApplicationIsInactive = true
    }

    public override func viewDidLayout() {
        super.viewDidLayout()
        windowSizer.windowChanged(to: view.bounds.size)
    }

    /// Makes the SwiftUI view fill the full area provided by the view controller.
    private func attach(_ host: HostingController<TracerMainView>) {
        host.view.frame = self.view.bounds
        self.view.addSubview(host.view)
        host.view.translatesAutoresizingMaskIntoConstraints = false
        host.view.topAnchor.constraint(equalTo: self.view.topAnchor).isActive = true
        host.view.leadingAnchor.constraint(equalTo: self.view.leadingAnchor).isActive = true
        host.view.trailingAnchor.constraint(equalTo: self.view.trailingAnchor).isActive = true
        host.view.bottomAnchor.constraint(equalTo: self.view.bottomAnchor).isActive = true
        self.view.bringSubviewToFront(host.view)
    }

}
