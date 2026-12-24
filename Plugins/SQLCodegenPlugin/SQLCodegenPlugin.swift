import PackagePlugin

/// SwiftPM Build Tool Plugin: scans the target for `.sq` / `.sql` / `.sqm` files and
/// runs `SQLCodegenTool` over them at build time, generating typed Swift
/// queries (`GeneratedSQL.swift`) in the plugin work directory.
@main
struct SQLCodegenPlugin: BuildToolPlugin {
    func createBuildCommands(context: PluginContext, target: Target) async throws -> [Command] {
        guard let sourceModule = target.sourceModule else { return [] }
        let sqlFiles = sourceModule.sourceFiles.filter { file in
            let ext = file.url.pathExtension.lowercased()
            return ext == "sq" || ext == "sql" || ext == "sqm"
        }
        guard !sqlFiles.isEmpty else { return [] }

        let tool = try context.tool(named: "SQLCodegenTool")
        let outputURL = context.pluginWorkDirectoryURL.appending(path: "GeneratedSQL.swift")
        let inputURLs = sqlFiles.map(\.url)

        return [
            .buildCommand(
                displayName: "Generating SQL code from \(inputURLs.count) SQL file(s)",
                executable: tool.url,
                arguments: ["--output", outputURL.path] + inputURLs.map(\.path),
                inputFiles: inputURLs,
                outputFiles: [outputURL]
            )
        ]
    }
}
