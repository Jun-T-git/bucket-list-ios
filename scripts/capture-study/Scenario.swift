import AppKit

// The runner receives only the URL or local input file. Review criteria and
// expected answers are kept outside the model request and input manifest.
struct Scenario: Decodable {
    let id: Int
    let kind: String
    let input: String
}

struct Observation: Encodable {
    let id, round: Int
    let method, title: String
    let evidence: Bool
    let inputMS, decisionMS: Int
    let rejected: String?
    let confirmedRead: Bool?
}

@main @MainActor struct ScenarioRun {
    static var fetched: LinkMetadata?
    struct Input {
        let item: Scenario
        let url: URL?
        let metadata: LinkMetadata?
        let image: ImageWish?
        let text: String
        let ms: Int
    }

    static func prepare(_ item: Scenario) async -> Input {
        let start = ProcessInfo.processInfo.systemUptime
        if item.kind == "url" {
            guard let url = URL(string: item.input), url.scheme == "https", URLSafety.isSafe(url) else {
                fatalError("Invalid public URL at id \(item.id)")
            }
            let m = await MetadataFetcher.fetch(url)
            let time = Study.time(start)
            #if PAIRED
            if let bytes = m.replay {
                return Input(item:item,url:url,metadata:m,image:nil,text:bytes.isEmpty ? "" : "HTML",ms:time)
            }
            #endif
            let social = PostContext.supports(m.sourceType)
            let fields = [m.placeName, social && m.sourceType != .youtube ? nil : m.title, m.description]
            let parts = fields.compactMap { $0 }.map { social ? PostContext.clean($0) : $0 }
                .filter { !GenericTitle.isGeneric($0) }
            let body = parts.joined(separator: "\n")
            return Input(item:item,url:url,metadata:m,image:nil,text:String(body.prefix(2500)),ms:time)
        }
        guard ["screen","photo"].contains(item.kind),
              let bitmap = ScreenshotCapture.thumbnail(source: CGImageSourceCreateWithURL(URL(fileURLWithPath:item.input) as CFURL,nil)) else {
            fatalError("Invalid image at id \(item.id)")
        }
        let image = await ScreenshotCapture.recognize(image:bitmap,lines:nil)
        let text = (image.lines + [image.visual?.subject].compactMap { $0 }).joined(separator:"\n")
        return Input(item:item,url:nil,metadata:nil,image:image,text:text,ms:Study.time(start))
    }

    static func evaluate(_ input: Input, method: Character, round: Int) async throws {
        let tags = Tags.defaults
        let start = ProcessInfo.processInfo.systemUptime
        var title = ""
        var rejected: String?
        var confirmedRead: Bool?
        #if PAIRED
        if let m = input.metadata, let data = m.replay {
            fetched = method == "A" ? MetadataFetcher.originalHead(m, data: data)
                : MetadataFetcher.withHead(m, data: data, charset: m.encoding)
        }
        if method == "A" {
            if let source = input.image {
                let image = OriginalImageWish(lines: source.lines, labels: source.labels)
                _ = image.candidates(tags: tags)
                let reading = await image.interpret()
                title = image.candidates(tags: tags, model: reading).first?.title ?? ""
            } else if let url = input.url {
                fetched = fetched ?? input.metadata
                let c = await OriginalGenerator.make(url: url, existingTags: tags)
                confirmedRead = c.readable && !c.shouldConfirm
                if (c.readable && !c.shouldConfirm) || c.isSocialSuggestion { title = c.title }
                fetched = nil
            }
        }
        let production: Character = "D"
        #else
        let production: Character = "A"
        #endif
        if method == production {
            if let image = input.image {
                _ = image.candidates(tags:tags)
                let reading = await image.interpret()
                title = image.candidates(tags:tags, model:reading).first?.title ?? ""
            } else if let url = input.url {
                fetched = fetched ?? input.metadata
                let c = await CandidateGenerator.make(url:url,existingTags:tags)
                confirmedRead = c.readable && !c.shouldConfirm
                if (c.readable && !c.shouldConfirm) || c.isSocialSuggestion { title = c.title }
                fetched = nil
            }
        } else if (method == "B" || method == "C") && !input.text.isEmpty {
            let p = await Study.predict(input.text, assisted:method == "C")
            if let p, Study.usable(p,input.text) {
                title = p.title
            } else {
                rejected = p == nil ? "no_response" : "validation"
                if let image = input.image { title = image.candidates(tags:tags).first?.title ?? "" }
                else { title = PostContext.draft(input.text,tags:tags)?.title ?? "" }
            }
        }
        let r = Observation(id:input.item.id,round:round,method:String(method),title:title,
                            evidence:!input.text.isEmpty,inputMS:input.ms,decisionMS:Study.time(start),rejected:rejected,confirmedRead:confirmedRead)
        print(String(decoding:try JSONEncoder().encode(r),as:UTF8.self))
        fflush(stdout)
    }

    static func main() async throws {
        guard SystemLanguageModel.default.availability == .available else { fatalError("Model unavailable") }
        let args = CommandLine.arguments
        let rows = try JSONDecoder().decode([Scenario].self,from:Data(contentsOf:URL(fileURLWithPath:args[1])))
        precondition(Set(rows.map(\.id)).count == rows.count)
        let rounds = args.count > 2 ? Int(args[2])! : 3
        precondition(rounds > 0)
        var inputs: [Input] = []
        for item in rows {
            inputs.append(await prepare(item))
            FileHandle.standardError.write(Data("Prepared \(inputs.count)/\(rows.count)\n".utf8))
        }
        let warm = "月夜の音楽会を見に行こう"
        _ = await Study.predict(warm, assisted:true)
        _ = await ImageWish(lines:[warm],labels:[:]).interpret()
        _ = await CandidateGenerator.resolve(metadata:LinkMetadata(resolvedURL: URL(string:"https://www.instagram.com/p/DEMO/")!,sourceType:.instagram,description:warm), memo:"",caption:"",existingTags:Tags.defaults)
        #if PAIRED
        _ = await OriginalImageWish(lines:[warm],labels:[:]).interpret()
        _ = await OriginalGenerator.resolve(metadata:LinkMetadata(resolvedURL: URL(string:"https://www.instagram.com/p/DEMO/")!,sourceType:.instagram,description:warm), memo:"",caption:"",existingTags:Tags.defaults)
        #endif
        let orders = ["ABC","BCA","CAB","ACB","CBA","BAC"]
        for round in 0..<rounds {
            for (i,item) in inputs.enumerated() {
                #if PAIRED
                let order = (i + round).isMultiple(of: 2) ? "AD" : "DA"
                #else
                let order = orders[3 * ((i / 3) % 2) + (i + round) % 3]
                #endif
                for method in order { try await evaluate(item,method:method,round:round+1) }
            }
        }
    }
}
