import Foundation
import SQLCodegenCore

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(1)
}

var output = "GeneratedSQL.swift"
var inputs: [String] = []

var rest = CommandLine.arguments.dropFirst()[...]
while let argument = rest.first {
    rest.removeFirst()
    if argument == "--output" {
        guard let value = rest.first else { fail("error: missing value for --output") }
        rest.removeFirst()
        output = value
    } else if argument.hasPrefix("--output=") {
        output = String(argument.dropFirst("--output=".count))
    } else if argument == "-h" || argument == "--help" {
        print("Usage: SQLCodegenTool [--output <path>] <input.sq | input.sql | input.sqm> ...")
        exit(0)
    } else if argument.hasPrefix("--") {
        fail("error: unknown option '\(argument)'")
    } else {
        inputs.append(argument)
    }
}

guard !inputs.isEmpty else { fail("error: no input files") }

do {
    let parser = SQParser()
    var files: [SQFile] = []
    var migrations: [SQMigrationFile] = []

    for input in inputs {
        let ext = URL(fileURLWithPath: input).pathExtension.lowercased()
        guard ext == "sq" || ext == "sql" || ext == "sqm" else {
            fail("\(input): error: unsupported file extension '\(ext)' (expected .sq, .sql or .sqm)")
        }
        let content: String
        do {
            content = try String(contentsOfFile: input, encoding: .utf8)
        } catch {
            fail("\(input): error: could not read file: \(error.localizedDescription)")
        }
        do {
            if ext != "sqm" {
                files.append(try parser.parseSQ(content: content, file: input))
            } else {
                migrations.append(try parser.parseSQM(content: content, file: input))
            }
        } catch let error as SQLCodegenError {
            fail("\(error)")
        } catch {
            fail("\(input): error: \(error)")
        }
    }

    migrations.sort { $0.version < $1.version }
    for (left, right) in zip(migrations, migrations.dropFirst()) where left.version == right.version {
        fail("\(right.name): error: duplicate migration version \(right.version)")
    }

    // Tables before the rest: an index or view of one file may name a table of a later one.
    let schema = files.flatMap(\.schemaStatements)
    func isTable(_ s: SQSchemaStatement) -> Bool { s.sql.range(of: #"(?i)\bcreate\s+(virtual\s+)?table\b"#, options: .regularExpression) != nil }
    let validated = try SQLiteValidator().validate(
        schema: schema.filter(isTable) + schema.filter { !isTable($0) },
        named: files.flatMap(\.namedStatements),
        migrations: migrations)

    let source = SwiftEmitter().emit(files: files, validated: validated, migrations: migrations)

    let directory = (output as NSString).deletingLastPathComponent
    if !directory.isEmpty && !FileManager.default.fileExists(atPath: directory) {
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
    }
    try source.write(toFile: output, atomically: true, encoding: .utf8)

    print("Generated \(output) from \(inputs.count) input file(s) (\(validated.count) statements, \(migrations.count) migrations)")
} catch let error as SQLCodegenError {
    fail("\(error)")
} catch {
    fail("error: \(error)")
}
