import AppKit
import AVFoundation
import Foundation
import Vision

private struct Recording: Hashable {
    let channel: String
    let path: String
    let modificationDate: Date
}

private struct Candidate: Codable {
    let channel: String
    let recordingPath: String
    let recordingName: String
    let timestampSeconds: Int
    let durationSeconds: Int
    let thumbnail: String
    let reason: String
    let ocrText: String?
    let confidence: Float?
    let signature: [UInt8]
}

private struct CachedRecording: Codable {
    let path: String
    let modificationTime: Int64
    let intervalSeconds: Int
    let tailSeconds: Int
    let candidates: [Candidate]
}

private struct CachedReport: Codable {
    let version: Int
    let recordings: [CachedRecording]
}

private struct ConfigChannel: Decodable {
    let username: String
    let recordingHistory: [String]?
}

private struct Sample {
    let seconds: Double
    let signature: [UInt8]
    let image: CGImage
    let text: String?
    let confidence: Float?
    let ocrMatched: Bool
    let hasPerson: Bool
}

private struct Options {
    var configPath = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/ChaturbateDVR/channels.json").path
    var outputDirectory = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/ChaturbateDVR/break-screen-audit").path
    var limit = 50
    var intervalSeconds = 15
    var tailSeconds = 300
    var channel: String?
    var dryRun = false
    var force = false
    var openReport = false
}

private let phrases = [
    "brb", "be right back", "back soon", "back later", "on break",
    "taking a break", "break time", "show is over", "stream is over",
    "livestream ending", "live stream ending", "stream ending",
    "broadcast is over", "end of show", "end of stream",
    "livestream ended", "live stream ended", "stream ended",
    "thanks for watching", "thank you for watching", "see you next time",
    "see you tomorrow", "see you soon", "see you later", "goodnight",
    "signing off", "going offline", "im offline", "i am offline",
    "offline for the night"
]

private func usage() -> Never {
    print("""
    Usage: swift scripts/audit-break-screens.swift [options]

    Scans a bounded number of recent recordings and creates an offline HTML review.
    Existing caches are reused; the script never modifies channels.json or recordings.

      --config <path>       Channel config JSON
      --output-dir <path>   Report and cache directory
      --limit <n>           Newest recordings to inspect (default: 50)
      --interval <seconds>  Sampling interval (default: 15)
      --tail <seconds>      Only inspect the end of each recording (default: 300)
      --channel <name>      Restrict the scan to one channel
      --dry-run             Estimate work without decoding video
      --force               Ignore the cache and rescan selected recordings
      --open                Open the generated report in the default browser
    """)
    exit(0)
}

private func parseOptions() -> Options {
    var options = Options()
    var index = 1
    while index < CommandLine.arguments.count {
        let argument = CommandLine.arguments[index]
        func value() -> String {
            guard index + 1 < CommandLine.arguments.count else {
                fputs("Missing value for \(argument)\n", stderr)
                exit(2)
            }
            index += 1
            return CommandLine.arguments[index]
        }
        switch argument {
        case "--config": options.configPath = (value() as NSString).expandingTildeInPath
        case "--output-dir": options.outputDirectory = (value() as NSString).expandingTildeInPath
        case "--limit": options.limit = max(1, Int(value()) ?? 50)
        case "--interval": options.intervalSeconds = max(5, Int(value()) ?? 15)
        case "--tail": options.tailSeconds = max(options.intervalSeconds, Int(value()) ?? 300)
        case "--channel": options.channel = value().lowercased()
        case "--dry-run": options.dryRun = true
        case "--force": options.force = true
        case "--open": options.openReport = true
        case "-h", "--help": usage()
        default:
            fputs("Unknown option: \(argument)\n", stderr)
            usage()
        }
        index += 1
    }
    return options
}

private func recordings(from path: String, channelFilter: String?) throws -> [Recording] {
    let data = try Data(contentsOf: URL(fileURLWithPath: path))
    let channels = try JSONDecoder().decode([ConfigChannel].self, from: data)
    var result = [Recording]()
    for channel in channels where channelFilter == nil || channel.username.lowercased() == channelFilter {
        for rawPath in channel.recordingHistory ?? [] {
            let normalized = (rawPath as NSString).expandingTildeInPath
            let url = URL(fileURLWithPath: normalized)
            guard FileManager.default.fileExists(atPath: url.path),
                  let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
                  let modificationDate = attributes[.modificationDate] as? Date else {
                continue
            }
            result.append(Recording(
                channel: channel.username,
                path: url.standardized.path,
                modificationDate: modificationDate
            ))
        }
    }
    return result.sorted { $0.modificationDate > $1.modificationDate }
}

private func normalized(_ text: String) -> String {
    text.lowercased()
        .folding(options: [.diacriticInsensitive, .caseInsensitive], locale: .current)
        .components(separatedBy: CharacterSet.alphanumerics.inverted)
        .filter { !$0.isEmpty }
        .joined(separator: " ")
}

private func matchedBreakPhrase(in text: String) -> String? {
    let normalizedText = normalized(text)
    if let phrase = phrases.first(where: { normalizedText.contains($0) }) {
        return phrase
    }
    return normalizedText.split(separator: " ").contains("break") ? "break" : nil
}

private func recognizeText(in image: CGImage) -> (String?, Float?, Bool) {
    let request = VNRecognizeTextRequest()
    request.recognitionLevel = .fast
    request.revision = VNRecognizeTextRequestRevision3
    request.usesLanguageCorrection = false
    do {
        try VNImageRequestHandler(cgImage: image, options: [:]).perform([request])
        let candidates = (request.results ?? []).compactMap { observation -> (String, Float)? in
            guard let candidate = observation.topCandidates(1).first,
                  candidate.confidence >= 0.45 else {
                return nil
            }
            return (candidate.string, candidate.confidence)
        }
        let text = candidates.map(\.0).joined(separator: "\n")
        let matched = matchedBreakPhrase(in: text) != nil
        return (text.isEmpty ? nil : text, candidates.map(\.1).max(), matched)
    } catch {
        return (nil, nil, false)
    }
}

private func hasVisiblePerson(in image: CGImage) -> Bool {
    let faceRequest = VNDetectFaceRectanglesRequest()
    let fullBodyRequest = VNDetectHumanRectanglesRequest()
    fullBodyRequest.upperBodyOnly = false
    let upperBodyRequest = VNDetectHumanRectanglesRequest()
    upperBodyRequest.upperBodyOnly = true
    do {
        try VNImageRequestHandler(cgImage: image, options: [:]).perform([
            faceRequest,
            fullBodyRequest,
            upperBodyRequest
        ])
        return !(faceRequest.results?.isEmpty ?? true)
            || !(fullBodyRequest.results?.isEmpty ?? true)
            || !(upperBodyRequest.results?.isEmpty ?? true)
    } catch {
        return true
    }
}

private func signature(for image: CGImage) -> [UInt8]? {
    let width = 48
    let height = 27
    var pixels = [UInt8](repeating: 0, count: width * height)
    guard let context = CGContext(
        data: &pixels,
        width: width,
        height: height,
        bitsPerComponent: 8,
        bytesPerRow: width,
        space: CGColorSpaceCreateDeviceGray(),
        bitmapInfo: CGImageAlphaInfo.none.rawValue
    ) else {
        return nil
    }
    context.interpolationQuality = .medium
    context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
    let count = Double(pixels.count)
    let mean = pixels.reduce(0.0) { $0 + Double($1) } / count
    let variance = pixels.reduce(0.0) {
        let delta = Double($1) - mean
        return $0 + delta * delta
    } / count
    let standardDeviation = max(24.0, sqrt(variance))
    return pixels.map { pixel in
        let normalizedPixel = 128.0 + (Double(pixel) - mean) * 48.0 / standardDeviation
        return UInt8(max(0.0, min(255.0, normalizedPixel)))
    }
}

private func difference(_ lhs: [UInt8], _ rhs: [UInt8]) -> Double {
    guard lhs.count == rhs.count, !lhs.isEmpty else { return 1 }
    let total = zip(lhs, rhs).reduce(0) { $0 + abs(Int($1.0) - Int($1.1)) }
    return Double(total) / Double(lhs.count * 255)
}

private func thumbnailData(_ image: CGImage) -> Data? {
    let bitmap = NSBitmapImageRep(cgImage: image)
    return bitmap.representation(using: .jpeg, properties: [.compressionFactor: 0.72])
}

private func scan(
    recording: Recording,
    options: Options,
    thumbnailsDirectory: URL
) async -> [Candidate] {
    let asset = AVURLAsset(url: URL(fileURLWithPath: recording.path))
    guard let mediaDuration = try? await asset.load(.duration) else { return [] }
    let duration = mediaDuration.seconds
    guard duration.isFinite, duration > 0 else { return [] }

    let generator = AVAssetImageGenerator(asset: asset)
    generator.appliesPreferredTrackTransform = true
    generator.maximumSize = CGSize(width: 960, height: 540)
    generator.requestedTimeToleranceBefore = CMTime(seconds: 0.5, preferredTimescale: 600)
    generator.requestedTimeToleranceAfter = CMTime(seconds: 0.5, preferredTimescale: 600)

    let start = max(0.0, duration - Double(options.tailSeconds))
    var samples = [Sample]()
    var seconds = start
    while seconds <= duration {
        if let image = try? await generator.image(at: CMTime(seconds: seconds, preferredTimescale: 600)).image,
           let signature = signature(for: image) {
            let ocr = recognizeText(in: image)
            samples.append(Sample(
                seconds: seconds,
                signature: signature,
                image: image,
                text: ocr.0,
                confidence: ocr.1,
                ocrMatched: ocr.2,
                hasPerson: hasVisiblePerson(in: image)
            ))
        }
        seconds += Double(options.intervalSeconds)
    }

    var candidates = [Candidate]()
    var previous: Sample?
    var staticRunTransitions = 0
    let requiredStaticTransitions = max(1, Int(ceil(120.0 / Double(options.intervalSeconds))))
    var staticRunStart: Sample?

    func appendCandidate(sample: Sample, reason: String) {
        let matchKey = sample.ocrMatched ? matchedBreakPhrase(in: sample.text ?? "") : nil
        if candidates.contains(where: {
            $0.recordingPath == recording.path
                && (
                    ($0.reason == "OCR break phrase"
                        && reason == "OCR break phrase"
                        && matchedBreakPhrase(in: $0.ocrText ?? "") == matchKey)
                    || ($0.reason != "OCR break phrase"
                        && reason != "OCR break phrase"
                        && difference($0.signature, sample.signature) <= 0.035)
                )
                && $0.reason == reason
        }) {
            return
        }
        let basename = URL(fileURLWithPath: recording.path).deletingPathExtension().lastPathComponent
        let thumbnailName = "\(basename)-\(Int(sample.seconds)).jpg"
        let thumbnailURL = thumbnailsDirectory.appendingPathComponent(thumbnailName)
        if let data = thumbnailData(sample.image) {
            try? data.write(to: thumbnailURL, options: .atomic)
        }
        candidates.append(Candidate(
            channel: recording.channel,
            recordingPath: recording.path,
            recordingName: URL(fileURLWithPath: recording.path).lastPathComponent,
            timestampSeconds: Int(sample.seconds),
            durationSeconds: Int(duration),
            thumbnail: thumbnailName,
            reason: reason,
            ocrText: sample.text,
            confidence: sample.confidence,
            signature: sample.signature
        ))
    }

    for sample in samples {
        if sample.ocrMatched {
            appendCandidate(sample: sample, reason: "OCR break phrase")
        }
        if let previous,
           !previous.hasPerson,
           !sample.hasPerson,
           difference(previous.signature, sample.signature) <= 0.025 {
            if staticRunTransitions == 0 {
                staticRunStart = previous
            }
            staticRunTransitions += 1
        } else {
            staticRunTransitions = 0
            staticRunStart = nil
        }
        previous = sample
    }
    if staticRunTransitions >= requiredStaticTransitions,
       let finalSample = samples.last,
       let staticRunStart {
        let sustainedSeconds = Int(finalSample.seconds - staticRunStart.seconds)
        appendCandidate(
            sample: finalSample,
            reason: "Still without visible person through recording end (\(sustainedSeconds)s)"
        )
    }
    return candidates
}

private func htmlReport(candidates: [Candidate], scanned: Int, skipped: Int) throws -> String {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    let json = try encoder.encode(candidates)
    let jsonString = String(data: json, encoding: .utf8)!
        .replacingOccurrences(of: "<", with: "\\u003c")
    return """
    <!doctype html>
    <html><head><meta charset="utf-8"><title>Break Screen Review</title>
    <style>
    :root{color-scheme:dark;--bg:#0d1117;--card:#161b22;--border:#30363d;--text:#e6edf3;--muted:#8b949e;--accent:#2f81f7}
    *{box-sizing:border-box}body{margin:0;background:var(--bg);color:var(--text);font:14px -apple-system,BlinkMacSystemFont,sans-serif}
    header{position:sticky;top:0;z-index:2;background:rgba(13,17,23,.95);border-bottom:1px solid var(--border);padding:18px 24px}
    h1{font-size:22px;margin:0 0 12px}.bar{display:flex;gap:10px;flex-wrap:wrap;align-items:center}
    input,select,button{background:var(--card);color:var(--text);border:1px solid var(--border);border-radius:7px;padding:8px 10px}
    button{cursor:pointer}button:hover{border-color:var(--accent)}.meta{color:var(--muted)}
    main{padding:22px;display:grid;grid-template-columns:repeat(auto-fill,minmax(320px,1fr));gap:16px}
    .card{background:var(--card);border:1px solid var(--border);border-radius:12px;overflow:hidden}
    .card.dismissed{opacity:.35}.card img{display:block;width:100%;aspect-ratio:16/9;object-fit:cover}
    .body{padding:13px}.channel{font-size:17px;font-weight:650}.reason{display:inline-block;margin:8px 0;color:#79c0ff}
    .detail{color:var(--muted);font-size:12px;overflow-wrap:anywhere;margin:5px 0}.actions{display:flex;gap:8px;margin-top:12px}
    .actions a,.actions button{flex:1;text-align:center;text-decoration:none;font:inherit}
    </style></head><body>
    <header><h1>Break Screen Review</h1><div class="bar">
      <input id="search" placeholder="Filter channel or reason">
      <select id="reason">      <option value="">All candidate types</option><option>OCR break phrase</option><option>Still without visible person</option></select>
      <span class="meta">\(candidates.count) candidates · \(scanned) newly scanned · \(skipped) cached</span>
      <span class="meta">Save a candidate directly to the running ChaturbateDVR app.</span>
    </div></header><main id="cards"></main>
    <script id="data" type="application/json">\(jsonString)</script>
    <script>
    const candidates=JSON.parse(document.getElementById('data').textContent);
    const dismissed=new Set(JSON.parse(localStorage.getItem('break-screen-dismissed')||'[]'));
    const cards=document.getElementById('cards');
    const esc=s=>String(s??'').replace(/[&<>\"']/g,c=>({'&':'&amp;','<':'&lt;','>':'&gt;','\"':'&quot;',\"'\":'&#39;'}[c]));
    const key=c=>c.recordingPath+':'+c.timestampSeconds;
    function render(){
      const q=document.getElementById('search').value.toLowerCase();
      const reason=document.getElementById('reason').value;
      cards.innerHTML=candidates.filter(c=>(!reason||c.reason.includes(reason))&&[c.channel,c.reason,c.recordingName,c.ocrText].join(' ').toLowerCase().includes(q)).map(c=>{
        const isDismissed=dismissed.has(key(c)), time=new Date(c.timestampSeconds*1000).toISOString().slice(14,19);
        const href='file://'+encodeURI(c.recordingPath).replace(/#/g,'%23');
        return `<article class="card ${isDismissed?'dismissed':''}"><img src="thumbnails/${esc(c.thumbnail)}"><div class="body">
          <div class="channel">${esc(c.channel)}</div><span class="reason">${esc(c.reason)}</span>
          <div class="detail">${esc(c.recordingName)}</div><div class="detail">${time} of ${new Date(c.durationSeconds*1000).toISOString().slice(14,19)} · ${c.confidence==null?'no OCR confidence':(c.confidence.toFixed(2)+' OCR confidence')}</div>
          ${c.ocrText?`<div class="detail">OCR: ${esc(c.ocrText)}</div>`:''}
          <div class="actions"><a href="${href}"><button>Open recording</button></a><button class="approve" data-channel="${esc(c.channel)}" data-signature="${c.signature.join(',')}">Save as Break</button><button data-key="${esc(key(c))}">${isDismissed?'Restore':'Dismiss'}</button></div>
        </div></article>`;
      }).join('');
      cards.querySelectorAll('button[data-key]').forEach(button=>button.onclick=()=>{const k=button.dataset.key;dismissed.has(k)?dismissed.delete(k):dismissed.add(k);localStorage.setItem('break-screen-dismissed',JSON.stringify([...dismissed]));render()});
      cards.querySelectorAll('button.approve').forEach(button=>button.onclick=()=>{
        const bytes=Uint8Array.from(button.dataset.signature.split(',').map(Number));
        let binary='';for(const value of bytes)binary+=String.fromCharCode(value);
        const url='chaturbate-dvr://break-template/approve?channel='+encodeURIComponent(button.dataset.channel)+'&signature='+encodeURIComponent(btoa(binary));
        window.location.href=url;
      });
    }
    document.getElementById('search').oninput=render;document.getElementById('reason').onchange=render;render();
    </script></body></html>
    """
}

private let options = parseOptions()
private let selected = try recordings(from: options.configPath, channelFilter: options.channel).prefix(options.limit)
private let estimatedFrames = selected.count * (options.tailSeconds / options.intervalSeconds + 1)
print("Selected \(selected.count) recordings; estimated samples: \(estimatedFrames).")
if options.dryRun {
    print("Dry run complete; no media was decoded and no files were changed.")
    exit(0)
}

private let outputDirectory = URL(fileURLWithPath: options.outputDirectory, isDirectory: true)
private let thumbnailsDirectory = outputDirectory.appendingPathComponent("thumbnails")
try FileManager.default.createDirectory(at: thumbnailsDirectory, withIntermediateDirectories: true)
private let cacheURL = outputDirectory.appendingPathComponent("cache.json")
private let decoder = JSONDecoder()
private let oldCache = (try? decoder.decode(CachedReport.self, from: Data(contentsOf: cacheURL)))
    ?? CachedReport(version: 3, recordings: [])
private var cachedByPath = Dictionary(uniqueKeysWithValues: (oldCache.version == 3 ? oldCache.recordings : []).map {
    ($0.path, $0)
})
private var candidates = [Candidate]()
private var scanned = 0
for (index, recording) in selected.enumerated() {
    let modificationTime = Int64(recording.modificationDate.timeIntervalSince1970)
    if !options.force,
       let cached = cachedByPath[recording.path],
       cached.modificationTime == modificationTime,
       cached.intervalSeconds == options.intervalSeconds,
       cached.tailSeconds == options.tailSeconds {
        candidates.append(contentsOf: cached.candidates)
        continue
    }
    print("[\(index + 1)/\(selected.count)] \(recording.channel) · \(URL(fileURLWithPath: recording.path).lastPathComponent)")
    let found = await scan(recording: recording, options: options, thumbnailsDirectory: thumbnailsDirectory)
    let cached = CachedRecording(
        path: recording.path,
        modificationTime: modificationTime,
        intervalSeconds: options.intervalSeconds,
        tailSeconds: options.tailSeconds,
        candidates: found
    )
    cachedByPath[recording.path] = cached
    let interimCache = CachedReport(version: 3, recordings: cachedByPath.values.sorted {
        $0.path < $1.path
    })
    if let data = try? JSONEncoder().encode(interimCache) {
        try? data.write(to: cacheURL, options: .atomic)
    }
    candidates.append(contentsOf: found)
    scanned += 1
}

private let cache = CachedReport(version: 3, recordings: cachedByPath.values.sorted {
    $0.path < $1.path
})
private let encoder = JSONEncoder()
encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
try encoder.encode(cache).write(to: cacheURL, options: .atomic)
private let reportURL = outputDirectory.appendingPathComponent("index.html")
try htmlReport(
    candidates: candidates.sorted {
        $0.channel == $1.channel ? $0.recordingPath > $1.recordingPath : $0.channel < $1.channel
    },
    scanned: scanned,
    skipped: selected.count - scanned
).write(to: reportURL, atomically: true, encoding: .utf8)
print("Report: \(reportURL.path)")
print("Candidates: \(candidates.count)")
print("Open with: open \"\(reportURL.path)\"")
if options.openReport {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/open")
    process.arguments = [reportURL.path]
    try? process.run()
}
