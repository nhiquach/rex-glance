import Foundation
import GlanceCore

public enum CropUploader {
    public static func attachCrops(
        to notes: [SteeringNote], imageData: Data?, target: GlanceTarget
    ) async -> [SteeringNote] {
        guard let imageData else { return notes }
        var result = notes
        for index in result.indices {
            guard !Task.isCancelled else { break }
            guard result[index].cropPath == nil,
                  let crop = ImageCropRenderer.renderCrop(imageData: imageData, anchor: result[index].anchor) else {
                continue
            }
            result[index].cropPath = crop.path
            if let server = RexScreen.server(for: target),
               let path = await upload(crop, server: server, session: target.sessionID) {
                result[index].cropPath = path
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
