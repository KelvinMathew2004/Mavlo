import Foundation

enum MovieTrashTarget {
    /// Expand to the parent only when its contents look like a single movie package.
    static func dedicatedFolder(for file: URL, protectedPaths: Set<String>,
                                fileManager: FileManager = .default) -> URL? {
        let folder = file.deletingLastPathComponent()
        let canonicalFolder = folder.resolvingSymlinksInPath().standardizedFileURL.path
        guard let values = try? folder.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
              values.isDirectory == true, values.isSymbolicLink == false,
              !protectedPaths.contains(where: { path in
                  let protected = URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL.path
                  return protected == canonicalFolder || protected.hasPrefix(canonicalFolder + "/")
              }) else { return nil }

        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey]
        guard let children = try? fileManager.contentsOfDirectory(at: folder,
                  includingPropertiesForKeys: Array(keys)),
              children.contains(where: { $0.lastPathComponent == file.lastPathComponent }) else { return nil }

        let stems = [
            file.deletingPathExtension().lastPathComponent.lowercased(),
            folder.lastPathComponent.lowercased()
        ]
        let subtitleExtensions: Set<String> = ["srt", "ass", "ssa", "vtt", "sub", "idx", "sup", "smi"]
        let companionExtensions: Set<String> = ["nfo", "jpg", "jpeg", "png", "webp", "txt"]
        let subtitleFolderNames: Set<String> = ["subs", "subtitles"]
        for child in children {
            let name = child.lastPathComponent
            guard let item = try? child.resourceValues(forKeys: keys.union([.isDirectoryKey])),
                  item.isSymbolicLink == false else { return nil }
            if item.isDirectory == true, subtitleFolderNames.contains(name.lowercased()),
               let subtitles = try? fileManager.contentsOfDirectory(at: child, includingPropertiesForKeys: Array(keys)),
               subtitles.allSatisfy({ subtitle in
                   guard let values = try? subtitle.resourceValues(forKeys: keys),
                         values.isRegularFile == true, values.isSymbolicLink == false else { return false }
                   return subtitle.lastPathComponent == ".DS_Store" || subtitleExtensions.contains(subtitle.pathExtension.lowercased())
               }) { continue }

            guard item.isRegularFile == true else { return nil }
            if name == file.lastPathComponent || name == ".DS_Store" { continue }

            let ext = child.pathExtension.lowercased()
            let stem = child.deletingPathExtension().lastPathComponent.lowercased()
            guard companionExtensions.contains(ext)
                  || (subtitleExtensions.contains(ext)
                      && stems.contains(where: { stem == $0 || stem.hasPrefix($0 + ".") })) else { return nil }
        }
        return folder
    }
}
