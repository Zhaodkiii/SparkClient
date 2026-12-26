import SwiftUI
@preconcurrency import SceneKit

enum ArchivePortrait: String, CaseIterable {
    case automatic, Doctor, Woman, Man, Girl, Boy, Grandma, Grandpa

    static func suggested(for member: Member?, asOf date: Date = .now) -> Self {
        guard let member else { return .Doctor }
        let age = member.birthDate.flatMap {
            Calendar(identifier: .gregorian).dateComponents([.year], from: $0, to: date).year
        }
        switch (member.gender.lowercased(), age) {
        case ("female", .some(0..<18)): return .Girl
        case ("male", .some(0..<18)): return .Boy
        case ("female", .some(65...)): return .Grandma
        case ("male", .some(65...)): return .Grandpa
        case ("female", _): return .Woman
        case ("male", _): return .Man
        default: return .Doctor
        }
    }

    var title: String { L10n.text("home.avatar." + rawValue) }
    var asset: String { "Archive" + rawValue }
}

/// Only the selected portrait is loaded until the 3D viewer or the gallery is opened.
struct ArchiveDoctorView: View {
    let member: Member?
    let accountID: Int64

    var body: some View {
        let key = "archive.avatar.\(accountID).\(member?.id ?? 0)"
        MemberPortrait(member: member, key: key).id(key)
    }
}

private struct MemberPortrait: View {
    @Environment(\.dynamicTypeSize) private var typeSize
    let member: Member?
    @AppStorage private var selection: ArchivePortrait
    @State private var preview = false
    @State private var picker = false

    init(member: Member?, key: String) {
        self.member = member
        _selection = AppStorage(wrappedValue: .automatic, key)
    }

    private var portrait: ArchivePortrait {
        selection == .automatic ? .suggested(for: member) : selection
    }

    var body: some View {
        VStack(spacing: 0) {
            Button {
                preview = true
            } label: {
                Image(portrait.asset + "Portrait")
                    .resizable().scaledToFit()
                    .scaleEffect(typeSize >= .xxLarge || portrait == .Girl || portrait == .Grandpa || portrait == .Grandma || portrait == .Man ? 1.0 : 1.17, anchor: .bottom)
                    .shadow(color: Color.indigo.opacity(0.12), radius: 8, y: 6)
                    .overlay(alignment: .bottomTrailing) {
                        Image(systemName: "view.3d").font(.caption.bold()).foregroundStyle(.blue)
                            .padding(6).background(.regularMaterial, in: Circle())
                    }
            }
            .background(alignment: .bottom) {
                Ellipse().fill(.white.opacity(0.55)).frame(height: 18)
                    .shadow(color: .blue.opacity(0.13), radius: 8, y: 4)
            }
            .accessibilityLabel(portrait.title + " · 3D")
            if member != nil {
                Button { picker = true } label: {
                    Label(L10n.text("home.avatar.choose"), systemImage: "person.crop.circle")
                        .font(.caption.weight(.medium)).padding(.horizontal, 12).padding(.vertical, 7)
                        .background(.regularMaterial, in: Capsule()).frame(minHeight: 44)
                }
            }
        }
        .buttonStyle(.plain)
        .sheet(isPresented: $preview) { ArchiveModelViewer(portrait: portrait) }
        .sheet(isPresented: $picker) {
            NavigationStack {
                ScrollView {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 96))], spacing: 14) {
                        ForEach(ArchivePortrait.allCases, id: \.self) { item in
                            Button {
                                selection = item
                                picker = false
                            } label: {
                                VStack {
                                    if item == .automatic {
                                        Image(systemName: "sparkles").font(.largeTitle).frame(height: 112)
                                    } else {
                                        Image(item.asset + "Portrait").resizable().scaledToFit().frame(height: 112)
                                    }
                                    Text(item.title).font(.caption.bold())
                                }
                                .frame(maxWidth: .infinity).padding(.vertical, 12)
                                .background(Color.blue.opacity(selection == item ? 0.18 : 0.05), in: RoundedRectangle(cornerRadius: 16))
                                .overlay(alignment: .topTrailing) {
                                    if item == selection { Image(systemName: "checkmark.circle.fill").padding(5) }
                                }
                            }.accessibilityAddTraits(item == selection ? .isSelected : [])
                        }
                    }.padding()
                }
                .navigationTitle(member?.name ?? "").navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .cancellationAction) { Button(L10n.text("common.cancel")) { picker = false } } }
            }
            .presentationDetents([.large])
        }
    }
}

private struct ArchiveModelViewer: View {
    let portrait: ArchivePortrait
    @Environment(\.dismiss) private var dismiss
    @State private var model: LoadedModel?
    @State private var failed = false
    @State private var rotation: Float = 0

    /// Only the loading task touches the scene until it is handed to SceneView.
    nonisolated private struct LoadedModel: @unchecked Sendable {
        let scene: SCNScene
        let camera: SCNNode
        let turntable = SCNNode()

        init(url: URL) throws {
            scene = try SCNScene(url: url)
            // Blender exports Z-up. Rotate once into SceneKit's Y-up camera space.
            let upright = SCNNode()
            for child in scene.rootNode.childNodes { upright.addChildNode(child) }
            upright.eulerAngles.x = -.pi / 2
            turntable.addChildNode(upright)
            scene.rootNode.addChildNode(turntable)
            let bounds = scene.rootNode.boundingSphere
            camera = SCNNode()
            let lens = SCNCamera()
            lens.fieldOfView = 42
            lens.automaticallyAdjustsZRange = true
            camera.camera = lens
            camera.position = SCNVector3(bounds.center.x, bounds.center.y,
                                         bounds.center.z + max(bounds.radius * 3.0, 0.01))
            scene.rootNode.addChildNode(camera)
        }
    }

    var body: some View {
        NavigationStack {
            Group {
                if let model {
                    SceneView(scene: model.scene, pointOfView: model.camera,
                              options: [.autoenablesDefaultLighting],
                              preferredFramesPerSecond: 60, antialiasingMode: .multisampling4X)
                        .contentShape(Rectangle())
                        .gesture(DragGesture(minimumDistance: 4)
                            .onChanged { value in
                                model.turntable.eulerAngles.y = rotation + Float(value.translation.width) * 0.012
                            }
                            .onEnded { _ in rotation = model.turntable.eulerAngles.y })
                        .onTapGesture(count: 2) {
                            rotation = 0
                            model.turntable.eulerAngles.y = 0
                        }
                } else if failed {
                    Image(portrait.asset + "Portrait").resizable().scaledToFit().padding()
                } else {
                    ProgressView()
                }
            }
            .navigationTitle(portrait.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(L10n.text("common.done")) { dismiss() }
                }
            }
            .task {
                guard let url = Bundle.main.url(forResource: portrait.asset, withExtension: "usdz") else {
                    failed = true
                    return
                }
                let loaded = await Task.detached(priority: .userInitiated) { try? LoadedModel(url: url) }.value
                guard !Task.isCancelled else { return }
                model = loaded
                failed = loaded == nil
            }
        }
    }
}
