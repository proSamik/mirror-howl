import CoreMediaIO
import Foundation

// The camera extension's entry point: publish the provider and run forever.
let providerSource = CameraProviderSource(clientQueue: nil)
CMIOExtensionProvider.startService(provider: providerSource.provider)
CFRunLoopRun()
