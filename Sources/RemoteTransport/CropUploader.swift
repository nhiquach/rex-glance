import Foundation
import GlanceCore

public enum CropUploader {
    public static func attachCrops(
        to notes: [SteeringNote], imageData: Data?, target: GlanceTarget
    ) async -> [SteeringNote] {
        await attachCrops(to: notes, imageData: imageData, target: target, uploader: upload)
    }

    public static func attachCrops(
        to notes: [SteeringNote], imageData: Data?, target: GlanceTarget,
        uploader: @Sendable (URL, String, String?) async -> String?
    ) async -> [SteeringNote] {
        guard let imageData else { return notes }
        let server = RexScreen.server(for: target)
        var result = notes
        for index in result.indices {
            guard !Task.isCancelled else { break }
            guard result[index].cropPath == nil,
                  let crop = ImageCropRenderer.renderCrop(imageData: imageData, anchor: result[index].anchor) else {
                continue
            }
            let path: String?
            if let server {
                path = await uploader(crop, server, target.sessionID)
            } else {
                path = crop.path
            }
            result[index].cropPath = path
            if let server, path == nil {
                result[index].cropStatus = .uploadFailed
                result[index].cropError = "Could not upload visual crop to \(server)"
            } else {
                result[index].cropStatus = .attached
                result[index].cropError = nil
            }
        }
        return result
    }

    private static func upload(_ crop: URL, server: String, session: String?) async -> String? {
        let remote = "/tmp/glance-\(crop.lastPathComponent)"
        var rexArguments = ["cp"]
        if let session, !session.isEmpty { rexArguments += ["-s", session] }
        rexArguments += [crop.path, ":" + remote]
        if (try? await RexCLI.run(rexArguments, server: server)) != nil {
            return remote
        }

        guard !Task.isCancelled, let destination = SSHControlMasterAdapter.destination(server),
              // SCP treats an unbracketed colon as the boundary between its host and path.
              !destination.host.contains(":") || destination.host.hasSuffix("]") else { return nil }
        var arguments = SSHControlMasterAdapter.connectionOptions
        if let port = destination.port { arguments += ["-P", String(port)] }
        arguments += ["--", crop.path, destination.host + ":" + remote]
        return (try? await ProcessRunner.checked("/usr/bin/scp", arguments: arguments)) == nil ? nil : remote
    }
}
