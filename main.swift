//
//  main.swift
//  plantplan
//
//  Created by Tirawat Nantamas on 10/1/2568 BE.
//

import SwiftUI
import PhotosUI
import Foundation
import Combine
import AVFoundation
import CoreLocation
import LocalAuthentication
import Vision
import Speech
import FirebaseCore
import FirebaseAuth
import FirebaseFirestore
import FirebaseStorage

// MARK: - API Configuration
struct APIConfig {
    static let GEMINI_API_KEY = "AIzaSyC-iSyQeROeHB6XbDPdIDd4TbpFDNAnB2g"
    static let GEMINI_MODEL = "gemini-2.5-flash"
    static let GEMINI_BASE = "https://generativelanguage.googleapis.com/v1beta/models"
    static let DEEPSEEK_API_KEY = "sk-f1eddd7b1b264610a677cbefbaee4b3a"
    static let DEEPSEEK_BASE = "https://api.deepseek.com/v1/chat/completions"
}

// MARK: - Firebase Manager
class FirebaseManager: ObservableObject {
    static let shared = FirebaseManager()
    let auth = Auth.auth()
    let db = Firestore.firestore()
    let storage = Storage.storage()
    
    @Published var currentUser: User?
    @Published var userProfile: UserProfile?
    @Published var isLoading = false
    
    private init() {
        checkAuthState()
    }
    
    func checkAuthState() {
        auth.addStateDidChangeListener { [weak self] _, user in
            DispatchQueue.main.async {
                self?.currentUser = user
                if let user = user {
                    self?.loadUserProfile(userId: user.uid)
                } else {
                    self?.userProfile = nil
                }
            }
        }
    }
    
    func loadUserProfile(userId: String) {
        db.collection("users").document(userId).getDocument { [weak self] snapshot, error in
            guard error == nil, let data = snapshot?.data() else { return }
            
            DispatchQueue.main.async {
                self?.userProfile = UserProfile(
                    id: userId,
                    email: data["email"] as? String ?? "",
                    displayName: data["displayName"] as? String ?? "",
                    photoURL: data["photoURL"] as? String,
                    createdAt: (data["createdAt"] as? Timestamp)?.dateValue() ?? Date(),
                    analysisCount: data["analysisCount"] as? Int ?? 0
                )
            }
        }
    }
    
    func signIn(email: String, password: String) async throws {
        isLoading = true
        defer { isLoading = false }
        try await auth.signIn(withEmail: email, password: password)
    }
    
    func signUp(email: String, password: String, displayName: String) async throws {
        isLoading = true
        defer { isLoading = false }
        
        let result = try await auth.createUser(withEmail: email, password: password)
        
        try await db.collection("users").document(result.user.uid).setData([
            "email": email,
            "displayName": displayName,
            "createdAt": Timestamp(date: Date()),
            "analysisCount": 0
        ])
        
        let changeRequest = result.user.createProfileChangeRequest()
        changeRequest.displayName = displayName
        try await changeRequest.commitChanges()
    }
    
    func signOut() throws {
        try auth.signOut()
    }
    
    func resetPassword(email: String) async throws {
        try await auth.sendPasswordReset(withEmail: email)
    }
    
    func saveAnalysis(_ result: DiagnosisResult, userId: String) async throws {
        var imageURL: String?
        
        if let imageData = result.imageData {
            let storageRef = storage.reference().child("analyses/\(userId)/\(result.id.uuidString).jpg")
            _ = try await storageRef.putDataAsync(imageData)
            imageURL = try await storageRef.downloadURL().absoluteString
        }
        
        try await db.collection("users").document(userId)
            .collection("analyses").document(result.id.uuidString).setData([
                "plantName": result.plantName,
                "diseaseTH": result.disease.nameTH,
                "diseaseEN": result.disease.nameEN,
                "pathogen": result.disease.pathogen,
                "confidence": result.confidence,
                "severity": result.severity,
                "symptoms": result.symptoms,
                "immediateActions": result.treatments.immediate,
                "chemicalTreatments": result.treatments.chemical,
                "organicTreatments": result.treatments.organic,
                "prevention": result.prevention,
                "source": result.source,
                "imageURL": imageURL as Any,
                "location": result.location as Any,
                "timestamp": Timestamp(date: result.timestamp)
            ])
        
        try await db.collection("users").document(userId).updateData([
            "analysisCount": FieldValue.increment(Int64(1))
        ])
    }
    
    func loadAnalysisHistory(userId: String) async throws -> [DiagnosisResult] {
        let snapshot = try await db.collection("users").document(userId)
            .collection("analyses")
            .order(by: "timestamp", descending: true)
            .limit(to: 50)
            .getDocuments()
        
        return snapshot.documents.compactMap { doc -> DiagnosisResult? in
            let data = doc.data()
            guard let plantName = data["plantName"] as? String,
                  let diseaseTH = data["diseaseTH"] as? String,
                  let diseaseEN = data["diseaseEN"] as? String,
                  let pathogen = data["pathogen"] as? String,
                  let confidence = data["confidence"] as? Double,
                  let severity = data["severity"] as? String,
                  let timestamp = (data["timestamp"] as? Timestamp)?.dateValue() else {
                return nil
            }
            
            return DiagnosisResult(
                id: UUID(uuidString: doc.documentID) ?? UUID(),
                timestamp: timestamp,
                plantName: plantName,
                disease: DiseaseInfo(nameTH: diseaseTH, nameEN: diseaseEN, pathogen: pathogen),
                confidence: confidence,
                severity: severity,
                symptoms: data["symptoms"] as? [String] ?? [],
                treatments: TreatmentPlan(
                    immediate: data["immediateActions"] as? [String] ?? [],
                    chemical: data["chemicalTreatments"] as? [String] ?? [],
                    organic: data["organicTreatments"] as? [String] ?? []
                ),
                prevention: data["prevention"] as? [String] ?? [],
                source: data["source"] as? String ?? "",
                imageData: nil,
                location: data["location"] as? String
            )
        }
    }
    
    func deleteAnalysis(analysisId: String, userId: String) async throws {
        try await db.collection("users").document(userId)
            .collection("analyses").document(analysisId).delete()
        
        try await db.collection("users").document(userId).updateData([
            "analysisCount": FieldValue.increment(Int64(-1))
        ])
    }
}

// MARK: - User Profile Model
struct UserProfile: Identifiable, Codable {
    let id: String
    let email: String
    let displayName: String
    let photoURL: String?
    let createdAt: Date
    let analysisCount: Int
}

// MARK: - Voice Assistant Manager
class VoiceAssistantManager: NSObject, ObservableObject {
    @Published var isListening = false
    @Published var isSpeaking = false
    @Published var transcribedText = ""
    @Published var hasPermission = false
    
    private let speechRecognizer = SFSpeechRecognizer(locale: Locale(identifier: "th-TH"))
    private var recognitionRequest: SFSpeechAudioBufferRecognitionRequest?
    private var recognitionTask: SFSpeechRecognitionTask?
    private let audioEngine = AVAudioEngine()
    private let speechSynthesizer = AVSpeechSynthesizer()
    
    override init() {
        super.init()
        requestPermissions()
        setupAudioSession()
    }
    
    private func requestPermissions() {
        SFSpeechRecognizer.requestAuthorization { [weak self] status in
            DispatchQueue.main.async {
                self?.hasPermission = status == .authorized
            }
        }
        
        AVAudioSession.sharedInstance().requestRecordPermission { [weak self] granted in
            DispatchQueue.main.async {
                if let self = self {
                    self.hasPermission = self.hasPermission && granted
                }
            }
        }
    }
    
    private func setupAudioSession() {
        do {
            try AVAudioSession.sharedInstance().setCategory(.playAndRecord, mode: .default, options: [.defaultToSpeaker])
            try AVAudioSession.sharedInstance().setActive(true)
        } catch {
            print("Failed to setup audio session: \(error)")
        }
    }
    
    func startListening() {
        guard hasPermission else { return }
        
        if let recognitionTask = recognitionTask {
            recognitionTask.cancel()
            self.recognitionTask = nil
        }
        
        recognitionRequest = SFSpeechAudioBufferRecognitionRequest()
        guard let recognitionRequest = recognitionRequest else { return }
        
        recognitionRequest.shouldReportPartialResults = true
        
        let inputNode = audioEngine.inputNode
        let recordingFormat = inputNode.outputFormat(forBus: 0)
        
        inputNode.installTap(onBus: 0, bufferSize: 1024, format: recordingFormat) { [weak self] buffer, _ in
            self?.recognitionRequest?.append(buffer)
        }
        
        audioEngine.prepare()
        
        do {
            try audioEngine.start()
            isListening = true
            transcribedText = ""
        } catch {
            print("Failed to start audio engine: \(error)")
            return
        }
        
        recognitionTask = speechRecognizer?.recognitionTask(with: recognitionRequest) { [weak self] result, error in
            DispatchQueue.main.async {
                if let result = result {
                    self?.transcribedText = result.bestTranscription.formattedString
                    if result.isFinal {
                        self?.stopListening()
                    }
                }
                if error != nil {
                    self?.stopListening()
                }
            }
        }
    }
    
    func stopListening() {
        audioEngine.stop()
        audioEngine.inputNode.removeTap(onBus: 0)
        recognitionRequest?.endAudio()
        recognitionTask?.cancel()
        isListening = false
        recognitionRequest = nil
        recognitionTask = nil
    }
    
    func speak(_ text: String) {
        let utterance = AVSpeechUtterance(string: text)
        utterance.voice = AVSpeechSynthesisVoice(language: "th-TH")
        utterance.rate = 0.5
        utterance.pitchMultiplier = 1.0
        utterance.volume = 1.0
        
        isSpeaking = true
        speechSynthesizer.speak(utterance)
        
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
            if !(self?.speechSynthesizer.isSpeaking ?? false) {
                self?.isSpeaking = false
            }
        }
    }
    
    func stopSpeaking() {
        speechSynthesizer.stopSpeaking(at: .immediate)
        isSpeaking = false
    }
}

// MARK: - Location Manager
class LocationManager: NSObject, ObservableObject, CLLocationManagerDelegate {
    @Published var location: CLLocation?
    @Published var locationString = "ไม่ทราบตำแหน่ง"
    @Published var authorizationStatus: CLAuthorizationStatus = .notDetermined
    
    private let manager = CLLocationManager()
    private let geocoder = CLGeocoder()
    
    override init() {
        super.init()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyBest
    }
    
    func requestLocationPermission() {
        manager.requestWhenInUseAuthorization()
    }
    
    func startUpdatingLocation() {
        manager.startUpdatingLocation()
    }
    
    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        authorizationStatus = manager.authorizationStatus
        if authorizationStatus == .authorizedWhenInUse || authorizationStatus == .authorizedAlways {
            startUpdatingLocation()
        }
    }
    
    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let location = locations.last else { return }
        self.location = location
        
        geocoder.reverseGeocodeLocation(location) { [weak self] placemarks, error in
            if let placemark = placemarks?.first {
                let province = placemark.administrativeArea ?? ""
                let district = placemark.locality ?? ""
                self?.locationString = "\(district), \(province)"
            }
        }
    }
}

// MARK: - App Model
class AppModel: ObservableObject {
    @Published var currentTab = 0
    @Published var analysisHistory: [DiagnosisResult] = []
    @Published var isAnalyzing = false
    @Published var currentImage: UIImage?
    @Published var lastError: String?
    @Published var chatMessages: [ChatMessage] = []
    @Published var analysisMode: AnalysisMode = .gemini
    @Published var showingOnboarding = false
    
    enum AnalysisMode: String, CaseIterable {
        case gemini = "Gemini AI"
        case deepseek = "DeepSeek Vision"
        
        var icon: String {
            switch self {
            case .gemini: return "sparkles"
            case .deepseek: return "brain.head.profile"
            }
        }
        
        var description: String {
            switch self {
            case .gemini: return "Google AI ที่เชี่ยวชาญด้านการวิเคราะห์ภาพ"
            case .deepseek: return "AI ขั้นสูงเฉพาะทางด้านวิเคราะห์ภาพความแม่นยำสูง"
            }
        }
    }
    
    init() {
        loadAnalysisMode()
        checkOnboarding()
        initializeChatMessages()
    }
    
    private func initializeChatMessages() {
        if chatMessages.isEmpty {
            chatMessages.append(ChatMessage(
                text: "สวัสดีค่ะ! หนูชื่อน้องกรีน ผู้ช่วย AI ด้านการเกษตรของพี่ค่ะ พร้อมให้คำปรึกษาเรื่องพืชทุกเมื่อค่ะ",
                isUser: false
            ))
        }
    }
    
    func checkOnboarding() {
        showingOnboarding = !UserDefaults.standard.bool(forKey: "hasCompletedOnboarding")
    }
    
    func completeOnboarding() {
        UserDefaults.standard.set(true, forKey: "hasCompletedOnboarding")
        showingOnboarding = false
    }
    
    func loadAnalysisMode() {
        if let modeString = UserDefaults.standard.string(forKey: "analysisMode"),
           let mode = AnalysisMode(rawValue: modeString) {
            analysisMode = mode
        }
    }
    
    func setAnalysisMode(_ mode: AnalysisMode) {
        analysisMode = mode
        UserDefaults.standard.set(mode.rawValue, forKey: "analysisMode")
    }
    
    func loadUserHistory() {
        guard let userId = FirebaseManager.shared.currentUser?.uid else { return }
        
        Task {
            do {
                let history = try await FirebaseManager.shared.loadAnalysisHistory(userId: userId)
                await MainActor.run {
                    self.analysisHistory = history
                }
            } catch {
                await MainActor.run {
                    self.lastError = error.localizedDescription
                }
            }
        }
    }
    
    func saveAnalysis(_ result: DiagnosisResult) {
        guard let userId = FirebaseManager.shared.currentUser?.uid else { return }
        
        analysisHistory.insert(result, at: 0)
        
        Task {
            do {
                try await FirebaseManager.shared.saveAnalysis(result, userId: userId)
            } catch {
                await MainActor.run {
                    self.lastError = error.localizedDescription
                }
            }
        }
    }
    
    func deleteAnalysis(_ result: DiagnosisResult) {
        guard let userId = FirebaseManager.shared.currentUser?.uid else { return }
        
        if let index = analysisHistory.firstIndex(where: { $0.id == result.id }) {
            analysisHistory.remove(at: index)
        }
        
        Task {
            do {
                try await FirebaseManager.shared.deleteAnalysis(analysisId: result.id.uuidString, userId: userId)
            } catch {
                await MainActor.run {
                    self.lastError = error.localizedDescription
                }
            }
        }
    }
}

// MARK: - Data Models
struct DiagnosisResult: Identifiable, Codable {
    let id: UUID
    let timestamp: Date
    let plantName: String
    let disease: DiseaseInfo
    let confidence: Double
    let severity: String
    let symptoms: [String]
    let treatments: TreatmentPlan
    let prevention: [String]
    let source: String
    let imageData: Data?
    let location: String?
    
    init(id: UUID = UUID(), timestamp: Date = Date(), plantName: String, disease: DiseaseInfo, confidence: Double, severity: String, symptoms: [String], treatments: TreatmentPlan, prevention: [String], source: String, imageData: Data?, location: String?) {
        self.id = id
        self.timestamp = timestamp
        self.plantName = plantName
        self.disease = disease
        self.confidence = confidence
        self.severity = severity
        self.symptoms = symptoms
        self.treatments = treatments
        self.prevention = prevention
        self.source = source
        self.imageData = imageData
        self.location = location
    }
}

struct DiseaseInfo: Codable {
    let nameTH: String
    let nameEN: String
    let pathogen: String
}

struct TreatmentPlan: Codable {
    let immediate: [String]
    let chemical: [String]
    let organic: [String]
}

struct ChatMessage: Identifiable, Codable {
    let id = UUID()
    let text: String
    let isUser: Bool
    let timestamp = Date()
    let isVoiceMessage: Bool
    
    init(text: String, isUser: Bool, isVoiceMessage: Bool = false) {
        self.text = text
        self.isUser = isUser
        self.isVoiceMessage = isVoiceMessage
    }
}

struct OnboardingPage {
    let image: String
    let title: String
    let description: String
    let color: Color
}

// MARK: - DeepSeek API Models
struct DeepSeekRequest: Codable {
    let model: String
    let messages: [DeepSeekMessage]
    let temperature: Double
    let maxTokens: Int
    let stream: Bool
    
    enum CodingKeys: String, CodingKey {
        case model, messages, temperature, stream
        case maxTokens = "max_tokens"
    }
}

struct DeepSeekMessage: Codable {
    let role: String
    let content: [DeepSeekContent]
}

struct DeepSeekContent: Codable {
    let type: String
    let text: String?
    let imageUrl: DeepSeekImageUrl?
    
    enum CodingKeys: String, CodingKey {
        case type, text
        case imageUrl = "image_url"
    }
}

struct DeepSeekImageUrl: Codable {
    let url: String
}

struct DeepSeekResponse: Codable {
    let choices: [DeepSeekChoice]
}

struct DeepSeekChoice: Codable {
    let message: DeepSeekResponseMessage
}

struct DeepSeekResponseMessage: Codable {
    let content: String
}

// MARK: - Gemini API Models
struct GeminiRequest: Codable {
    let contents: [GeminiContent]
    let generationConfig: GenerationConfig
    
    struct GeminiContent: Codable {
        let parts: [Part]
    }
    
    struct Part: Codable {
        let text: String?
        let inlineData: InlineData?
        
        enum CodingKeys: String, CodingKey {
            case text
            case inlineData = "inline_data"
        }
    }
    
    struct InlineData: Codable {
        let mimeType: String
        let data: String
        
        enum CodingKeys: String, CodingKey {
            case mimeType = "mime_type"
            case data
        }
    }
    
    struct GenerationConfig: Codable {
        let temperature: Double
        let maxOutputTokens: Int
        
        enum CodingKeys: String, CodingKey {
            case temperature
            case maxOutputTokens = "maxOutputTokens"
        }
    }
}

struct GeminiResponse: Codable {
    let candidates: [Candidate]
    
    struct Candidate: Codable {
        let content: Content
    }
    
    struct Content: Codable {
        let parts: [Part]
    }
    
    struct Part: Codable {
        let text: String
    }
}

struct AnalysisResponse: Codable {
    let plantName: String
    let disease: Disease
    let confidence: Double
    let severity: String
    let symptoms: [String]
    let treatments: Treatments
    let prevention: [String]
    
    struct Disease: Codable {
        let nameTH: String
        let nameEN: String
        let pathogen: String
    }
    
    struct Treatments: Codable {
        let immediate: [String]
        let chemical: [String]
        let organic: [String]
    }
}

// MARK: - API Errors
enum APIError: LocalizedError {
    case imageProcessingFailed
    case invalidResponse
    case noContent
    case invalidJSON
    case networkError(String)
    
    var errorDescription: String? {
        switch self {
        case .imageProcessingFailed:
            return "ไม่สามารถประมวลผลรูปภาพได้"
        case .invalidResponse:
            return "ได้รับการตอบกลับที่ไม่ถูกต้องจาก API"
        case .noContent:
            return "ไม่พบเนื้อหาในการตอบกลับ"
        case .invalidJSON:
            return "ไม่สามารถแปลงข้อมูล JSON ได้"
        case .networkError(let message):
            return "เกิดข้อผิดพลาดเครือข่าย: \(message)"
        }
    }
}

// MARK: - AI Assistant Service
class AIAssistantService {
    static let shared = AIAssistantService()
    private init() {}
    
    func sendMessage(_ message: String) async throws -> String {
        let prompt = """
        คุณคือ "น้องกรีน" ผู้ช่วย AI ผู้เชี่ยวชาญด้านพืชและการเกษตรของประเทศไทย
        
        บุคลิกภาพ:
        - เป็นมิตร อบอุ่น กระตือรือร้น
        - ใช้ภาษาที่เข้าใจง่าย ไม่ซับซ้อนเกินไป
        - เรียกผู้ใช้ว่า "พี่" เสมอ
        - ให้คำตอบที่ปฏิบัติได้จริง
        - ตอบแบบสั้นๆ กระชับ เหมาะสำหรับการสนทนาด้วยเสียง
        
        ความเชี่ยวชาญ:
        1. โรคพืช: วินิจฉัยอาการ สาเหตุ และวิธีรักษาทั้งแบบเคมีและอินทรีย์
        2. การดูแลพืช: น้ำ แสง อุณหภูมิ การตัดแต่ง การขยายพันธุ์
        3. ปุ๋ยและธาตุอาหาร: ชนิด อัตราการใช้ เวลาที่เหมาะสม
        4. ศัตรูพืช: แมลง หนอน ไร หอย และวิธีป้องกันกำจัด
        5. เทคนิคการปลูก: การเตรียมดิน การเพาะเมล็ด การย้ายปลูก
        
        คำถามจากผู้ใช้: \(message)
        
        ตอบเป็นภาษาไทยแบบสั้นๆ กระชับ ไม่เกิน 100 คำ
        """
        
        let request = GeminiRequest(
            contents: [
                GeminiRequest.GeminiContent(
                    parts: [
                        GeminiRequest.Part(text: prompt, inlineData: nil)
                    ]
                )
            ],
            generationConfig: GeminiRequest.GenerationConfig(
                temperature: 0.7,
                maxOutputTokens: 512
            )
        )
        
        let url = URL(string: "\(APIConfig.GEMINI_BASE)/\(APIConfig.GEMINI_MODEL):generateContent?key=\(APIConfig.GEMINI_API_KEY)")!
        
        var urlRequest = URLRequest(url: url)
        urlRequest.httpMethod = "POST"
        urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        urlRequest.httpBody = try JSONEncoder().encode(request)
        
        let (data, response) = try await URLSession.shared.data(for: urlRequest)
        
        guard let httpResponse = response as? HTTPURLResponse,
              httpResponse.statusCode == 200 else {
            throw APIError.invalidResponse
        }
        
        let geminiResponse = try JSONDecoder().decode(GeminiResponse.self, from: data)
        
        guard let text = geminiResponse.candidates.first?.content.parts.first?.text else {
            throw APIError.noContent
        }
        
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    
    func analyzeWithDeepSeek(_ message: String, image: UIImage?) async throws -> String {
        var messages: [DeepSeekMessage] = []
        
        if let image = image,
           let imageData = image.jpegData(compressionQuality: 0.8) {
            let base64String = "data:image/jpeg;base64," + imageData.base64EncodedString()
            
            let analysisPrompt = """
            วิเคราะห์โรคพืชจากภาพนี้และตอบเป็นภาษาไทยในรูปแบบ JSON ดังนี้:
            {
                "plantName": "ชื่อพืช",
                "disease": {
                    "nameTH": "ชื่อโรคภาษาไทย",
                    "nameEN": "ชื่อโรคภาษาอังกฤษ",
                    "pathogen": "เชื้อสาเหตุ"
                },
                "confidence": ค่าความมั่นใจ 0-1,
                "severity": "เบา/ปานกลาง/รุนแรง",
                "symptoms": ["อาการ1", "อาการ2"],
                "treatments": {
                    "immediate": ["การรักษาเร่งด่วน1"],
                    "chemical": ["สารเคมี1"],
                    "organic": ["วิธีอินทรีย์1"]
                },
                "prevention": ["วิธีป้องกัน1"]
            }
            
            ตอบเฉพาะ JSON เท่านั้น
            """
            
            messages.append(DeepSeekMessage(
                role: "user",
                content: [
                    DeepSeekContent(type: "text", text: analysisPrompt, imageUrl: nil),
                    DeepSeekContent(type: "image_url", text: nil, imageUrl: DeepSeekImageUrl(url: base64String))
                ]
            ))
        }
        
        let request = DeepSeekRequest(
            model: "deepseek-vl",
            messages: messages,
            temperature: 0.3,
            maxTokens: 2048,
            stream: false
        )
        
        let url = URL(string: APIConfig.DEEPSEEK_BASE)!
        var urlRequest = URLRequest(url: url)
        urlRequest.httpMethod = "POST"
        urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        urlRequest.setValue("Bearer \(APIConfig.DEEPSEEK_API_KEY)", forHTTPHeaderField: "Authorization")
        urlRequest.httpBody = try JSONEncoder().encode(request)
        
        let (data, response) = try await URLSession.shared.data(for: urlRequest)
        
        guard let httpResponse = response as? HTTPURLResponse,
              httpResponse.statusCode == 200 else {
            throw APIError.invalidResponse
        }
        
        let deepSeekResponse = try JSONDecoder().decode(DeepSeekResponse.self, from: data)
        
        guard let content = deepSeekResponse.choices.first?.message.content else {
            throw APIError.noContent
        }
        
        return content.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

// MARK: - Plant Disease Analyzer
class PlantDiseaseAnalyzer {
    static let shared = PlantDiseaseAnalyzer()
    private init() {}
    
    func analyzeWithGemini(image: UIImage, location: String? = nil) async throws -> DiagnosisResult {
        guard let imageData = image.jpegData(compressionQuality: 0.8) else {
            throw APIError.imageProcessingFailed
        }
        
        let base64String = imageData.base64EncodedString()
        
        var prompt = """
        วิเคราะห์โรคพืชจากภาพนี้และตอบเป็นภาษาไทยในรูปแบบ JSON ดังนี้:
        {
            "plantName": "ชื่อพืช",
            "disease": {
                "nameTH": "ชื่อโรคภาษาไทย",
                "nameEN": "ชื่อโรคภาษาอังกฤษ",
                "pathogen": "เชื้อสาเหตุ"
            },
            "confidence": ค่าความมั่นใจ 0-1,
            "severity": "เบา/ปานกลาง/รุนแรง",
            "symptoms": ["อาการ1", "อาการ2"],
            "treatments": {
                "immediate": ["การรักษาเร่งด่วน1"],
                "chemical": ["สารเคมี1"],
                "organic": ["วิธีอินทรีย์1"]
            },
            "prevention": ["วิธีป้องกัน1"]
        }
        """
        
        if let location = location {
            prompt += "\n\nพื้นที่: \(location)"
        }
        
        prompt += "\n\nตอบเฉพาะ JSON เท่านั้น"
        
        let request = GeminiRequest(
            contents: [
                GeminiRequest.GeminiContent(
                    parts: [
                        GeminiRequest.Part(text: prompt, inlineData: nil),
                        GeminiRequest.Part(
                            text: nil,
                            inlineData: GeminiRequest.InlineData(
                                mimeType: "image/jpeg",
                                data: base64String
                            )
                        )
                    ]
                )
            ],
            generationConfig: GeminiRequest.GenerationConfig(
                temperature: 0.4,
                maxOutputTokens: 2048
            )
        )
        
        let url = URL(string: "\(APIConfig.GEMINI_BASE)/\(APIConfig.GEMINI_MODEL):generateContent?key=\(APIConfig.GEMINI_API_KEY)")!
        
        var urlRequest = URLRequest(url: url)
        urlRequest.httpMethod = "POST"
        urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        urlRequest.httpBody = try JSONEncoder().encode(request)
        
        let (data, response) = try await URLSession.shared.data(for: urlRequest)
        
        guard let httpResponse = response as? HTTPURLResponse,
              httpResponse.statusCode == 200 else {
            throw APIError.invalidResponse
        }
        
        let geminiResponse = try JSONDecoder().decode(GeminiResponse.self, from: data)
        
        guard let text = geminiResponse.candidates.first?.content.parts.first?.text else {
            throw APIError.noContent
        }
        
        let cleanedText = text
            .replacingOccurrences(of: "```json", with: "")
            .replacingOccurrences(of: "```", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        
        guard let jsonData = cleanedText.data(using: .utf8) else {
            throw APIError.invalidJSON
        }
        
        let analysisResult = try JSONDecoder().decode(AnalysisResponse.self, from: jsonData)
        
        return DiagnosisResult(
            plantName: analysisResult.plantName,
            disease: DiseaseInfo(
                nameTH: analysisResult.disease.nameTH,
                nameEN: analysisResult.disease.nameEN,
                pathogen: analysisResult.disease.pathogen
            ),
            confidence: analysisResult.confidence,
            severity: analysisResult.severity,
            symptoms: analysisResult.symptoms,
            treatments: TreatmentPlan(
                immediate: analysisResult.treatments.immediate,
                chemical: analysisResult.treatments.chemical,
                organic: analysisResult.treatments.organic
            ),
            prevention: analysisResult.prevention,
            source: "Gemini AI",
            imageData: imageData,
            location: location
        )
    }
    
    func analyzeWithDeepSeek(image: UIImage, location: String? = nil) async throws -> DiagnosisResult {
        guard let imageData = image.jpegData(compressionQuality: 0.8) else {
            throw APIError.imageProcessingFailed
        }
        
        let response = try await AIAssistantService.shared.analyzeWithDeepSeek("", image: image)
        
        let cleanedText = response
            .replacingOccurrences(of: "```json", with: "")
            .replacingOccurrences(of: "```", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        
        guard let jsonData = cleanedText.data(using: .utf8) else {
            throw APIError.invalidJSON
        }
        
        let analysisResult = try JSONDecoder().decode(AnalysisResponse.self, from: jsonData)
        
        return DiagnosisResult(
            plantName: analysisResult.plantName,
            disease: DiseaseInfo(
                nameTH: analysisResult.disease.nameTH,
                nameEN: analysisResult.disease.nameEN,
                pathogen: analysisResult.disease.pathogen
            ),
            confidence: analysisResult.confidence,
            severity: analysisResult.severity,
            symptoms: analysisResult.symptoms,
            treatments: TreatmentPlan(
                immediate: analysisResult.treatments.immediate,
                chemical: analysisResult.treatments.chemical,
                organic: analysisResult.treatments.organic
            ),
            prevention: analysisResult.prevention,
            source: "DeepSeek Vision",
            imageData: imageData,
            location: location
        )
    }
}

// MARK: - Main App
@main
struct PlantPlanApp: App {
    @StateObject private var appModel = AppModel()
    @StateObject private var locationManager = LocationManager()
    @StateObject private var voiceAssistant = VoiceAssistantManager()
    @StateObject private var firebaseManager = FirebaseManager.shared
    
    init() {
        FirebaseApp.configure()
        setupAppearance()
    }
    
    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(appModel)
                .environmentObject(locationManager)
                .environmentObject(voiceAssistant)
                .environmentObject(firebaseManager)
        }
    }
    
    private func setupAppearance() {
        let appearance = UINavigationBarAppearance()
        appearance.configureWithOpaqueBackground()
        appearance.backgroundColor = .systemBackground
        appearance.largeTitleTextAttributes = [
            .foregroundColor: UIColor.systemGreen,
            .font: UIFont.systemFont(ofSize: 34, weight: .bold)
        ]
        appearance.titleTextAttributes = [
            .foregroundColor: UIColor.systemGreen,
            .font: UIFont.systemFont(ofSize: 17, weight: .semibold)
        ]
        
        UINavigationBar.appearance().standardAppearance = appearance
        UINavigationBar.appearance().scrollEdgeAppearance = appearance
        UINavigationBar.appearance().compactAppearance = appearance
        
        let tabBarAppearance = UITabBarAppearance()
        tabBarAppearance.configureWithOpaqueBackground()
        UITabBar.appearance().standardAppearance = tabBarAppearance
        UITabBar.appearance().scrollEdgeAppearance = tabBarAppearance
    }
}

// MARK: - Root View
struct RootView: View {
    @EnvironmentObject var firebaseManager: FirebaseManager
    @EnvironmentObject var appModel: AppModel
    @State private var showingSplash = true
    
    var body: some View {
        ZStack {
            if showingSplash {
                ModernSplashView()
                    .transition(.opacity)
                    .onAppear {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                            withAnimation(.easeInOut(duration: 0.5)) {
                                showingSplash = false
                            }
                        }
                    }
            } else if firebaseManager.currentUser == nil {
                AuthenticationFlowView()
                    .transition(.move(edge: .trailing))
            } else if appModel.showingOnboarding {
                ModernOnboardingView()
                    .transition(.slide)
            } else {
                MainTabView()
                    .transition(.opacity)
                    .onAppear {
                        appModel.loadUserHistory()
                    }
            }
        }
    }
}

// Continue in next part...

// MARK: - Modern Splash View
struct ModernSplashView: View {
    @State private var scale: CGFloat = 0.8
    @State private var opacity: Double = 0
    @State private var rotationAngle: Double = 0
    
    var body: some View {
        ZStack {
            LinearGradient(
                colors: [
                    Color(hex: "10B981"),
                    Color(hex: "34D399"),
                    Color(hex: "6EE7B7")
                ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            .ignoresSafeArea()
            
            ForEach(0..<20) { index in
                Circle()
                    .fill(Color.white.opacity(0.1))
                    .frame(width: CGFloat.random(in: 20...60))
                    .position(
                        x: CGFloat.random(in: 0...UIScreen.main.bounds.width),
                        y: CGFloat.random(in: 0...UIScreen.main.bounds.height)
                    )
                    .animation(
                        Animation.easeInOut(duration: Double.random(in: 3...6))
                            .repeatForever(autoreverses: true)
                            .delay(Double(index) * 0.1),
                        value: opacity
                    )
            }
            
            VStack(spacing: 30) {
                ZStack {
                    Circle()
                        .fill(Color.white.opacity(0.2))
                        .frame(width: 160, height: 160)
                        .blur(radius: 20)
                    
                    Circle()
                        .fill(Color.white.opacity(0.3))
                        .frame(width: 140, height: 140)
                        .blur(radius: 10)
                    
                    Image(systemName: "leaf.circle.fill")
                        .font(.system(size: 80))
                        .foregroundStyle(
                            LinearGradient(
                                colors: [.white, .white.opacity(0.9)],
                                startPoint: .top,
                                endPoint: .bottom
                            )
                        )
                        .rotationEffect(.degrees(rotationAngle))
                }
                .scaleEffect(scale)
                .opacity(opacity)
                
                VStack(spacing: 12) {
                    Text("PlantPlan")
                        .font(.system(size: 48, weight: .bold, design: .rounded))
                        .foregroundColor(.white)
                    
                    Text("AI Plant Health Assistant")
                        .font(.system(size: 18, weight: .medium))
                        .foregroundColor(.white.opacity(0.9))
                    
                    HStack(spacing: 15) {
                        FeatureBadge(icon: "sparkles", text: "AI Powered")
                        FeatureBadge(icon: "waveform", text: "Voice Chat")
                    }
                }
                .opacity(opacity)
            }
        }
        .onAppear {
            withAnimation(.spring(response: 0.8, dampingFraction: 0.6)) {
                scale = 1.0
                opacity = 1.0
            }
            
            withAnimation(.linear(duration: 10).repeatForever(autoreverses: false)) {
                rotationAngle = 360
            }
        }
    }
}

struct FeatureBadge: View {
    let icon: String
    let text: String
    
    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: icon)
                .font(.caption2)
            Text(text)
                .font(.caption)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(Color.white.opacity(0.2))
        .cornerRadius(20)
        .foregroundColor(.white)
    }
}

// MARK: - Authentication Flow
struct AuthenticationFlowView: View {
    @State private var showingLogin = true
    
    var body: some View {
        ZStack {
            if showingLogin {
                LoginView(showingLogin: $showingLogin)
                    .transition(.asymmetric(
                        insertion: .move(edge: .leading),
                        removal: .move(edge: .trailing)
                    ))
            } else {
                RegisterView(showingLogin: $showingLogin)
                    .transition(.asymmetric(
                        insertion: .move(edge: .trailing),
                        removal: .move(edge: .leading)
                    ))
            }
        }
    }
}

// MARK: - Login View
struct LoginView: View {
    @EnvironmentObject var firebaseManager: FirebaseManager
    @Binding var showingLogin: Bool
    
    @State private var email = ""
    @State private var password = ""
    @State private var showingError = false
    @State private var errorMessage = ""
    @State private var showingForgotPassword = false
    @FocusState private var focusedField: Field?
    
    enum Field {
        case email, password
    }
    
    var body: some View {
        ZStack {
            Color(UIColor.systemGroupedBackground)
                .ignoresSafeArea()
            
            ScrollView {
                VStack(spacing: 30) {
                    loginHeader
                    loginForm
                    loginActions
                    dividerWithText
                    registerLink
                }
                .padding(.horizontal, 24)
                .padding(.top, 60)
            }
        }
        .alert("ข้อผิดพลาด", isPresented: $showingError) {
            Button("ตกลง", role: .cancel) {}
        } message: {
            Text(errorMessage)
        }
        .sheet(isPresented: $showingForgotPassword) {
            ForgotPasswordView()
        }
    }
    
    private var loginHeader: some View {
        VStack(spacing: 20) {
            Image(systemName: "leaf.circle.fill")
                .font(.system(size: 80))
                .foregroundStyle(
                    LinearGradient(
                        colors: [Color(hex: "10B981"), Color(hex: "34D399")],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )
            
            VStack(spacing: 8) {
                Text("ยินดีต้อนรับกลับ")
                    .font(.system(size: 32, weight: .bold))
                
                Text("เข้าสู่ระบบเพื่อใช้งาน PlantPlan")
                    .font(.subheadline)
                    .foregroundColor(.secondary)
            }
        }
    }
    
    private var loginForm: some View {
        VStack(spacing: 16) {
            ModernTextField(
                icon: "envelope.fill",
                placeholder: "อีเมล",
                text: $email,
                keyboardType: .emailAddress
            )
            .focused($focusedField, equals: .email)
            .textInputAutocapitalization(.never)
            
            ModernSecureField(
                icon: "lock.fill",
                placeholder: "รหัสผ่าน",
                text: $password
            )
            .focused($focusedField, equals: .password)
        }
    }
    
    private var loginActions: some View {
        VStack(spacing: 16) {
            Button(action: handleLogin) {
                HStack {
                    if firebaseManager.isLoading {
                        ProgressView()
                            .progressViewStyle(CircularProgressViewStyle(tint: .white))
                    } else {
                        Text("เข้าสู่ระบบ")
                            .font(.headline)
                    }
                }
                .frame(maxWidth: .infinity)
                .frame(height: 56)
                .background(
                    LinearGradient(
                        colors: [Color(hex: "10B981"), Color(hex: "34D399")],
                        startPoint: .leading,
                        endPoint: .trailing
                    )
                )
                .foregroundColor(.white)
                .cornerRadius(16)
                .shadow(color: Color(hex: "10B981").opacity(0.3), radius: 10, y: 5)
            }
            .disabled(firebaseManager.isLoading || email.isEmpty || password.isEmpty)
            .opacity(email.isEmpty || password.isEmpty ? 0.6 : 1.0)
            
            Button(action: { showingForgotPassword = true }) {
                Text("ลืมรหัสผ่าน?")
                    .font(.subheadline)
                    .foregroundColor(Color(hex: "10B981"))
            }
        }
    }
    
    private var dividerWithText: some View {
        HStack {
            Rectangle()
                .fill(Color.gray.opacity(0.3))
                .frame(height: 1)
            
            Text("หรือ")
                .font(.subheadline)
                .foregroundColor(.secondary)
                .padding(.horizontal, 16)
            
            Rectangle()
                .fill(Color.gray.opacity(0.3))
                .frame(height: 1)
        }
    }
    
    private var registerLink: some View {
        HStack {
            Text("ยังไม่มีบัญชี?")
                .foregroundColor(.secondary)
            
            Button(action: {
                withAnimation(.spring()) {
                    showingLogin = false
                }
            }) {
                Text("สมัครสมาชิก")
                    .fontWeight(.semibold)
                    .foregroundColor(Color(hex: "10B981"))
            }
        }
        .font(.subheadline)
    }
    
    private func handleLogin() {
        focusedField = nil
        
        Task {
            do {
                try await firebaseManager.signIn(email: email, password: password)
            } catch {
                await MainActor.run {
                    errorMessage = "อีเมลหรือรหัสผ่านไม่ถูกต้อง"
                    showingError = true
                }
            }
        }
    }
}

// MARK: - Register View
struct RegisterView: View {
    @EnvironmentObject var firebaseManager: FirebaseManager
    @Binding var showingLogin: Bool
    
    @State private var displayName = ""
    @State private var email = ""
    @State private var password = ""
    @State private var confirmPassword = ""
    @State private var showingError = false
    @State private var errorMessage = ""
    @FocusState private var focusedField: Field?
    
    enum Field {
        case displayName, email, password, confirmPassword
    }
    
    var body: some View {
        ZStack {
            Color(UIColor.systemGroupedBackground)
                .ignoresSafeArea()
            
            ScrollView {
                VStack(spacing: 30) {
                    registerHeader
                    registerForm
                    registerButton
                    loginLink
                }
                .padding(.horizontal, 24)
                .padding(.top, 60)
            }
        }
        .alert("ข้อผิดพลาด", isPresented: $showingError) {
            Button("ตกลง", role: .cancel) {}
        } message: {
            Text(errorMessage)
        }
    }
    
    private var registerHeader: some View {
        VStack(spacing: 20) {
            Image(systemName: "person.crop.circle.fill.badge.plus")
                .font(.system(size: 80))
                .foregroundStyle(
                    LinearGradient(
                        colors: [Color(hex: "10B981"), Color(hex: "34D399")],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )
            
            VStack(spacing: 8) {
                Text("สร้างบัญชีใหม่")
                    .font(.system(size: 32, weight: .bold))
                
                Text("เริ่มต้นใช้งาน PlantPlan วันนี้")
                    .font(.subheadline)
                    .foregroundColor(.secondary)
            }
        }
    }
    
    private var registerForm: some View {
        VStack(spacing: 16) {
            ModernTextField(
                icon: "person.fill",
                placeholder: "ชื่อที่แสดง",
                text: $displayName
            )
            .focused($focusedField, equals: .displayName)
            
            ModernTextField(
                icon: "envelope.fill",
                placeholder: "อีเมล",
                text: $email,
                keyboardType: .emailAddress
            )
            .focused($focusedField, equals: .email)
            .textInputAutocapitalization(.never)
            
            ModernSecureField(
                icon: "lock.fill",
                placeholder: "รหัสผ่าน (อย่างน้อย 6 ตัวอักษร)",
                text: $password
            )
            .focused($focusedField, equals: .password)
            
            ModernSecureField(
                icon: "lock.fill",
                placeholder: "ยืนยันรหัสผ่าน",
                text: $confirmPassword
            )
            .focused($focusedField, equals: .confirmPassword)
            
            if !password.isEmpty && password != confirmPassword {
                HStack {
                    Image(systemName: "exclamationmark.circle.fill")
                        .foregroundColor(.red)
                    Text("รหัสผ่านไม่ตรงกัน")
                        .font(.caption)
                        .foregroundColor(.red)
                    Spacer()
                }
            }
        }
    }
    
    private var registerButton: some View {
        Button(action: handleRegister) {
            HStack {
                if firebaseManager.isLoading {
                    ProgressView()
                        .progressViewStyle(CircularProgressViewStyle(tint: .white))
                } else {
                    Text("สมัครสมาชิก")
                        .font(.headline)
                }
            }
            .frame(maxWidth: .infinity)
            .frame(height: 56)
            .background(
                LinearGradient(
                    colors: [Color(hex: "10B981"), Color(hex: "34D399")],
                    startPoint: .leading,
                    endPoint: .trailing
                )
            )
            .foregroundColor(.white)
            .cornerRadius(16)
            .shadow(color: Color(hex: "10B981").opacity(0.3), radius: 10, y: 5)
        }
        .disabled(firebaseManager.isLoading || !isFormValid)
        .opacity(isFormValid ? 1.0 : 0.6)
    }
    
    private var loginLink: some View {
        HStack {
            Text("มีบัญชีอยู่แล้ว?")
                .foregroundColor(.secondary)
            
            Button(action: {
                withAnimation(.spring()) {
                    showingLogin = true
                }
            }) {
                Text("เข้าสู่ระบบ")
                    .fontWeight(.semibold)
                    .foregroundColor(Color(hex: "10B981"))
            }
        }
        .font(.subheadline)
    }
    
    private var isFormValid: Bool {
        !displayName.isEmpty &&
        !email.isEmpty &&
        password.count >= 6 &&
        password == confirmPassword
    }
    
    private func handleRegister() {
        focusedField = nil
        
        Task {
            do {
                try await firebaseManager.signUp(
                    email: email,
                    password: password,
                    displayName: displayName
                )
            } catch {
                await MainActor.run {
                    errorMessage = "ไม่สามารถสมัครสมาชิกได้ กรุณาลองใหม่"
                    showingError = true
                }
            }
        }
    }
}

// MARK: - Forgot Password View
struct ForgotPasswordView: View {
    @EnvironmentObject var firebaseManager: FirebaseManager
    @Environment(\.dismiss) var dismiss
    @State private var email = ""
    @State private var showingSuccess = false
    @State private var showingError = false
    @State private var errorMessage = ""
    
    var body: some View {
        NavigationView {
            Form {
                Section {
                    TextField("อีเมล", text: $email)
                        .textInputAutocapitalization(.never)
                        .keyboardType(.emailAddress)
                } header: {
                    Text("กรอกอีเมลของคุณ")
                } footer: {
                    Text("เราจะส่งลิงก์สำหรับรีเซ็ตรหัสผ่านไปยังอีเมลของคุณ")
                }
                
                Section {
                    Button(action: handleResetPassword) {
                        if firebaseManager.isLoading {
                            HStack {
                                Spacer()
                                ProgressView()
                                Spacer()
                            }
                        } else {
                            Text("ส่งลิงก์รีเซ็ตรหัสผ่าน")
                        }
                    }
                    .disabled(email.isEmpty || firebaseManager.isLoading)
                }
            }
            .navigationTitle("ลืมรหัสผ่าน")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("ปิด") {
                        dismiss()
                    }
                }
            }
            .alert("สำเร็จ", isPresented: $showingSuccess) {
                Button("ตกลง") {
                    dismiss()
                }
            } message: {
                Text("ส่งลิงก์รีเซ็ตรหัสผ่านไปยังอีเมลของคุณแล้ว")
            }
            .alert("ข้อผิดพลาด", isPresented: $showingError) {
                Button("ตกลง", role: .cancel) {}
            } message: {
                Text(errorMessage)
            }
        }
    }
    
    private func handleResetPassword() {
        Task {
            do {
                try await firebaseManager.resetPassword(email: email)
                await MainActor.run {
                    showingSuccess = true
                }
            } catch {
                await MainActor.run {
                    errorMessage = "ไม่พบอีเมลนี้ในระบบ"
                    showingError = true
                }
            }
        }
    }
}

// MARK: - Modern UI Components
struct ModernTextField: View {
    let icon: String
    let placeholder: String
    @Binding var text: String
    var keyboardType: UIKeyboardType = .default
    
    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: icon)
                .foregroundColor(.secondary)
                .frame(width: 20)
            
            TextField(placeholder, text: $text)
                .keyboardType(keyboardType)
        }
        .padding()
        .background(Color(UIColor.secondarySystemGroupedBackground))
        .cornerRadius(12)
    }
}

struct ModernSecureField: View {
    let icon: String
    let placeholder: String
    @Binding var text: String
    @State private var isSecure = true
    
    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: icon)
                .foregroundColor(.secondary)
                .frame(width: 20)
            
            if isSecure {
                SecureField(placeholder, text: $text)
            } else {
                TextField(placeholder, text: $text)
            }
            
            Button(action: { isSecure.toggle() }) {
                Image(systemName: isSecure ? "eye.slash" : "eye")
                    .foregroundColor(.secondary)
            }
        }
        .padding()
        .background(Color(UIColor.secondarySystemGroupedBackground))
        .cornerRadius(12)
    }
}

// MARK: - Color Extension
extension Color {
    init(hex: String) {
        let hex = hex.trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
        var int: UInt64 = 0
        Scanner(string: hex).scanHexInt64(&int)
        let a, r, g, b: UInt64
        switch hex.count {
        case 3:
            (a, r, g, b) = (255, (int >> 8) * 17, (int >> 4 & 0xF) * 17, (int & 0xF) * 17)
        case 6:
            (a, r, g, b) = (255, int >> 16, int >> 8 & 0xFF, int & 0xFF)
        case 8:
            (a, r, g, b) = (int >> 24, int >> 16 & 0xFF, int >> 8 & 0xFF, int & 0xFF)
        default:
            (a, r, g, b) = (1, 1, 1, 0)
        }

        self.init(
            .sRGB,
            red: Double(r) / 255,
            green: Double(g) / 255,
            blue:  Double(b) / 255,
            opacity: Double(a) / 255
        )
    }
}

// Continue in Part 3...

// MARK: - Modern Onboarding
struct ModernOnboardingView: View {
    @EnvironmentObject var appModel: AppModel
    @EnvironmentObject var locationManager: LocationManager
    @State private var currentPage = 0
    
    let pages: [OnboardingPage] = [
        OnboardingPage(
            image: "leaf.circle.fill",
            title: "ยินดีต้อนรับสู่ PlantPlan",
            description: "วิเคราะห์โรคพืชด้วย AI อัจฉริยะ\nพัฒนาโดยทีม SPU AIPreneur",
            color: Color(hex: "10B981")
        ),
        OnboardingPage(
            image: "camera.viewfinder",
            title: "วิเคราะห์แบบเรียลไทม์",
            description: "สแกนและวิเคราะห์โรคพืชได้ทันที\nด้วยเทคโนโลยี AI ล้ำสมัย",
            color: Color(hex: "3B82F6")
        ),
        OnboardingPage(
            image: "waveform",
            title: "Voice Chat ด้วยเสียง",
            description: "สนทนากับน้องกรีนด้วยเสียง\nสะดวก รวดเร็ว ใช้งานง่าย",
            color: Color(hex: "F59E0B")
        ),
        OnboardingPage(
            image: "brain.head.profile",
            title: "AI หลากหลายโมเดล",
            description: "เลือกใช้ Gemini หรือ DeepSeek\nตามความต้องการของคุณ",
            color: Color(hex: "8B5CF6")
        )
    ]
    
    var body: some View {
        ZStack {
            Color(UIColor.systemGroupedBackground)
                .ignoresSafeArea()
            
            VStack(spacing: 0) {
                TabView(selection: $currentPage) {
                    ForEach(0..<pages.count, id: \.self) { index in
                        ModernOnboardingPageView(page: pages[index])
                            .tag(index)
                    }
                }
                .tabViewStyle(PageTabViewStyle(indexDisplayMode: .never))
                
                VStack(spacing: 20) {
                    HStack(spacing: 8) {
                        ForEach(0..<pages.count, id: \.self) { index in
                            Capsule()
                                .fill(currentPage == index ? pages[index].color : Color.gray.opacity(0.3))
                                .frame(width: currentPage == index ? 32 : 8, height: 8)
                                .animation(.spring(), value: currentPage)
                        }
                    }
                    
                    Button(action: handleAction) {
                        Text(currentPage == pages.count - 1 ? "เริ่มใช้งาน" : "ถัดไป")
                            .font(.headline)
                            .foregroundColor(.white)
                            .frame(maxWidth: .infinity)
                            .frame(height: 56)
                            .background(pages[currentPage].color)
                            .cornerRadius(16)
                    }
                    .padding(.horizontal, 24)
                    
                    if currentPage < pages.count - 1 {
                        Button("ข้าม") {
                            completeOnboarding()
                        }
                        .foregroundColor(.secondary)
                    }
                }
                .padding(.bottom, 40)
            }
        }
    }
    
    private func handleAction() {
        if currentPage == pages.count - 1 {
            completeOnboarding()
        } else {
            withAnimation(.spring()) {
                currentPage += 1
            }
        }
    }
    
    private func completeOnboarding() {
        locationManager.requestLocationPermission()
        appModel.completeOnboarding()
    }
}

struct ModernOnboardingPageView: View {
    let page: OnboardingPage
    
    var body: some View {
        VStack(spacing: 40) {
            Spacer()
            
            ZStack {
                Circle()
                    .fill(page.color.opacity(0.1))
                    .frame(width: 200, height: 200)
                
                Circle()
                    .fill(page.color.opacity(0.2))
                    .frame(width: 160, height: 160)
                
                Image(systemName: page.image)
                    .font(.system(size: 80))
                    .foregroundColor(page.color)
            }
            
            VStack(spacing: 16) {
                Text(page.title)
                    .font(.system(size: 28, weight: .bold))
                    .multilineTextAlignment(.center)
                
                Text(page.description)
                    .font(.body)
                    .foregroundColor(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 40)
            }
            
            Spacer()
        }
    }
}

// MARK: - Main Tab View
struct MainTabView: View {
    @EnvironmentObject var appModel: AppModel
    
    var body: some View {
        TabView(selection: $appModel.currentTab) {
            HomeView()
                .tabItem {
                    Label("หน้าแรก", systemImage: "house.fill")
                }
                .tag(0)
            
            DiagnosisView()
                .tabItem {
                    Label("วิเคราะห์", systemImage: "camera.viewfinder")
                }
                .tag(1)
            
            LiveCameraView()
                .tabItem {
                    Label("Live Scan", systemImage: "camera.circle.fill")
                }
                .tag(2)
            
            VoiceChatView()
                .tabItem {
                    Label("Voice Chat", systemImage: "waveform")
                }
                .tag(3)
            
            ChatAssistantView()
                .tabItem {
                    Label("น้องกรีน", systemImage: "message.fill")
                }
                .tag(4)
            
            HistoryView()
                .tabItem {
                    Label("ประวัติ", systemImage: "clock.fill")
                }
                .tag(5)
            
            ProfileView()
                .tabItem {
                    Label("โปรไฟล์", systemImage: "person.fill")
                }
                .tag(6)
        }
        .accentColor(Color(hex: "10B981"))
    }
}

// MARK: - Home View
struct HomeView: View {
    @EnvironmentObject var appModel: AppModel
    @EnvironmentObject var locationManager: LocationManager
    @EnvironmentObject var firebaseManager: FirebaseManager
    
    var body: some View {
        NavigationView {
            ScrollView {
                VStack(spacing: 25) {
                    WelcomeCard()
                    AnalysisModeSelector()
                    
                    if locationManager.authorizationStatus == .authorizedWhenInUse ||
                       locationManager.authorizationStatus == .authorizedAlways {
                        LocationCard(location: locationManager.locationString)
                    }
                    
                    QuickActionsSection()
                    StatsCard()
                    FeaturesGrid()
                    
                    if !appModel.analysisHistory.isEmpty {
                        RecentAnalysisSection()
                    }
                    
                    CreditsSection()
                }
                .padding(.bottom, 30)
            }
            .navigationBarHidden(true)
            .background(Color(UIColor.systemGroupedBackground))
        }
    }
}

// MARK: - Home View Components
struct WelcomeCard: View {
    @EnvironmentObject var firebaseManager: FirebaseManager
    
    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            HStack {
                VStack(alignment: .leading, spacing: 8) {
                    Text("สวัสดี, \(firebaseManager.userProfile?.displayName ?? "ผู้ใช้")")
                        .font(.title2)
                        .fontWeight(.bold)
                        .foregroundColor(.white)
                    
                    Text("พร้อมวิเคราะห์โรคพืชวันนี้")
                        .font(.subheadline)
                        .foregroundColor(.white.opacity(0.9))
                }
                
                Spacer()
                
                Image(systemName: "leaf.circle.fill")
                    .font(.system(size: 50))
                    .foregroundColor(.white.opacity(0.9))
            }
            
            HStack(spacing: 15) {
                FeatureBadge(icon: "sparkles", text: "Gemini AI")
                FeatureBadge(icon: "brain.head.profile", text: "DeepSeek")
                FeatureBadge(icon: "waveform", text: "Voice")
            }
            .foregroundColor(.white)
        }
        .padding(25)
        .background(
            LinearGradient(
                colors: [Color(hex: "10B981"), Color(hex: "34D399")],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
        )
        .cornerRadius(20)
        .shadow(color: Color(hex: "10B981").opacity(0.3), radius: 15, y: 8)
        .padding(.horizontal)
    }
}

struct AnalysisModeSelector: View {
    @EnvironmentObject var appModel: AppModel
    
    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            Text("โหมดการวิเคราะห์")
                .font(.headline)
                .padding(.horizontal)
            
            HStack(spacing: 15) {
                ForEach(AppModel.AnalysisMode.allCases, id: \.self) { mode in
                    ModeButton(
                        mode: mode,
                        isSelected: appModel.analysisMode == mode,
                        action: { appModel.setAnalysisMode(mode) }
                    )
                }
            }
            .padding(.horizontal)
        }
    }
}

struct ModeButton: View {
    let mode: AppModel.AnalysisMode
    let isSelected: Bool
    let action: () -> Void
    
    var body: some View {
        Button(action: action) {
            VStack(spacing: 8) {
                Image(systemName: mode.icon)
                    .font(.title2)
                    .foregroundColor(isSelected ? .white : Color(hex: "10B981"))
                
                Text(mode.rawValue)
                    .font(.caption)
                    .fontWeight(.medium)
                    .foregroundColor(isSelected ? .white : .primary)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 15)
            .background(
                isSelected ?
                LinearGradient(colors: [Color(hex: "10B981"), Color(hex: "34D399")], startPoint: .leading, endPoint: .trailing) :
                LinearGradient(colors: [Color(UIColor.secondarySystemGroupedBackground), Color(UIColor.secondarySystemGroupedBackground)], startPoint: .leading, endPoint: .trailing)
            )
            .cornerRadius(15)
        }
    }
}

struct LocationCard: View {
    let location: String
    
    var body: some View {
        HStack {
            Image(systemName: "location.circle.fill")
                .font(.title2)
                .foregroundColor(Color(hex: "3B82F6"))
            
            VStack(alignment: .leading) {
                Text("พื้นที่ของคุณ")
                    .font(.caption)
                    .foregroundColor(.secondary)
                Text(location)
                    .font(.subheadline)
                    .fontWeight(.medium)
            }
            
            Spacer()
        }
        .padding()
        .background(Color(UIColor.secondarySystemGroupedBackground))
        .cornerRadius(15)
        .padding(.horizontal)
    }
}

struct QuickActionsSection: View {
    @EnvironmentObject var appModel: AppModel
    
    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            Text("เริ่มต้นใช้งาน")
                .font(.headline)
                .padding(.horizontal)
            
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 15) {
                    QuickActionCard(
                        icon: "camera.fill",
                        title: "ถ่ายภาพ",
                        subtitle: "วิเคราะห์รูป",
                        color: Color(hex: "3B82F6"),
                        action: { appModel.currentTab = 1 }
                    )
                    
                    QuickActionCard(
                        icon: "video.fill",
                        title: "Live Scan",
                        subtitle: "แบบเรียลไทม์",
                        color: Color(hex: "EF4444"),
                        action: { appModel.currentTab = 2 }
                    )
                    
                    QuickActionCard(
                        icon: "waveform",
                        title: "Voice Chat",
                        subtitle: "สนทนาด้วยเสียง",
                        color: Color(hex: "F59E0B"),
                        action: { appModel.currentTab = 3 }
                    )
                    
                    QuickActionCard(
                        icon: "message.fill",
                        title: "น้องกรีน",
                        subtitle: "แชทข้อความ",
                        color: Color(hex: "10B981"),
                        action: { appModel.currentTab = 4 }
                    )
                }
                .padding(.horizontal)
            }
        }
    }
}

struct QuickActionCard: View {
    let icon: String
    let title: String
    let subtitle: String
    let color: Color
    let action: () -> Void
    
    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 12) {
                Image(systemName: icon)
                    .font(.title)
                    .foregroundColor(.white)
                
                VStack(alignment: .leading, spacing: 4) {
                    Text(title)
                        .font(.headline)
                        .foregroundColor(.white)
                    
                    Text(subtitle)
                        .font(.caption)
                        .foregroundColor(.white.opacity(0.8))
                }
            }
            .frame(width: 140, height: 120)
            .padding()
            .background(
                LinearGradient(
                    colors: [color, color.opacity(0.8)],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
            )
            .cornerRadius(20)
            .shadow(color: color.opacity(0.3), radius: 10, y: 5)
        }
    }
}

struct StatsCard: View {
    @EnvironmentObject var firebaseManager: FirebaseManager
    
    var body: some View {
        HStack(spacing: 20) {
            StatItem(
                icon: "chart.line.uptrend.xyaxis",
                value: "\(firebaseManager.userProfile?.analysisCount ?? 0)",
                label: "การวิเคราะห์",
                color: Color(hex: "3B82F6")
            )
            
            Divider()
                .frame(height: 40)
            
            StatItem(
                icon: "leaf.fill",
                value: "100%",
                label: "ความแม่นยำ",
                color: Color(hex: "10B981")
            )
            
            Divider()
                .frame(height: 40)
            
            StatItem(
                icon: "star.fill",
                value: "4.9",
                label: "คะแนน",
                color: Color(hex: "F59E0B")
            )
        }
        .padding()
        .background(Color(UIColor.secondarySystemGroupedBackground))
        .cornerRadius(15)
        .padding(.horizontal)
    }
}

struct StatItem: View {
    let icon: String
    let value: String
    let label: String
    let color: Color
    
    var body: some View {
        VStack(spacing: 8) {
            Image(systemName: icon)
                .font(.title2)
                .foregroundColor(color)
            
            Text(value)
                .font(.title3)
                .fontWeight(.bold)
            
            Text(label)
                .font(.caption)
                .foregroundColor(.secondary)
        }
        .frame(maxWidth: .infinity)
    }
}

struct FeaturesGrid: View {
    let features = [
        ("Live Camera", "camera.viewfinder", Color(hex: "EF4444")),
        ("Voice Chat", "waveform", Color(hex: "F59E0B")),
        ("AI Assistant", "message.fill", Color(hex: "10B981")),
        ("Cloud Sync", "icloud.fill", Color(hex: "3B82F6")),
        ("DeepSeek AI", "brain.head.profile", Color(hex: "8B5CF6")),
        ("Location", "location.fill", Color(hex: "06B6D4"))
    ]
    
    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            Text("คุณสมบัติเด่น")
                .font(.headline)
                .padding(.horizontal)
            
            LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible()), GridItem(.flexible())], spacing: 15) {
                ForEach(features, id: \.0) { feature in
                    FeatureCard(title: feature.0, icon: feature.1, color: feature.2)
                }
            }
            .padding(.horizontal)
        }
    }
}

struct FeatureCard: View {
    let title: String
    let icon: String
    let color: Color
    
    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: icon)
                .font(.title2)
                .foregroundColor(color)
            
            Text(title)
                .font(.caption2)
                .fontWeight(.medium)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .frame(height: 80)
        .background(Color(UIColor.secondarySystemGroupedBackground))
        .cornerRadius(15)
    }
}

struct RecentAnalysisSection: View {
    @EnvironmentObject var appModel: AppModel
    
    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            HStack {
                Text("วิเคราะห์ล่าสุด")
                    .font(.headline)
                
                Spacer()
                
                Button("ดูทั้งหมด") {
                    appModel.currentTab = 5
                }
                .font(.subheadline)
                .foregroundColor(Color(hex: "10B981"))
            }
            .padding(.horizontal)
            
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 15) {
                    ForEach(appModel.analysisHistory.prefix(5)) { result in
                        RecentAnalysisCard(result: result)
                    }
                }
                .padding(.horizontal)
            }
        }
    }
}

struct RecentAnalysisCard: View {
    let result: DiagnosisResult
    @State private var showingDetail = false
    
    var body: some View {
        Button(action: { showingDetail = true }) {
            VStack(alignment: .leading, spacing: 8) {
                Text(result.plantName)
                    .font(.subheadline)
                    .fontWeight(.semibold)
                    .foregroundColor(.primary)
                
                Text(result.disease.nameTH)
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .lineLimit(1)
                
                HStack {
                    Label(result.severity, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption2)
                        .foregroundColor(severityColor(result.severity))
                    
                    Spacer()
                    
                    Text("\(Int(result.confidence * 100))%")
                        .font(.caption2)
                        .fontWeight(.bold)
                        .foregroundColor(Color(hex: "3B82F6"))
                }
                
                HStack {
                    Image(systemName: result.source.contains("DeepSeek") ? "brain.head.profile" : "sparkles")
                        .font(.caption2)
                    Text(result.source)
                        .font(.caption2)
                        .lineLimit(1)
                }
                .foregroundColor(.secondary)
            }
            .padding()
            .frame(width: 200)
            .background(Color(UIColor.secondarySystemGroupedBackground))
            .cornerRadius(15)
        }
        .sheet(isPresented: $showingDetail) {
            ResultDetailView(result: result)
        }
    }
    
    func severityColor(_ severity: String) -> Color {
        switch severity {
        case "เบา": return Color(hex: "F59E0B")
        case "ปานกลาง": return Color(hex: "F97316")
        case "รุนแรง": return Color(hex: "EF4444")
        default: return Color(hex: "10B981")
        }
    }
}

struct CreditsSection: View {
    var body: some View {
        VStack(spacing: 10) {
            Divider()
                .padding(.horizontal)
            
            VStack(spacing: 5) {
                Text("พัฒนาโดย")
                    .font(.caption)
                    .foregroundColor(.secondary)
                
                Text("SPU School of Entrepreneurship")
                    .font(.subheadline)
                    .fontWeight(.semibold)
                
                Text("SPU AI Club")
                    .font(.caption)
                    .foregroundColor(.secondary)
                
                HStack(spacing: 15) {
                    HStack(spacing: 5) {
                        Image(systemName: "sparkles")
                        Text("Gemini")
                    }
                    
                    HStack(spacing: 5) {
                        Image(systemName: "brain.head.profile")
                        Text("DeepSeek")
                    }
                    
                    HStack(spacing: 5) {
                        Image(systemName: "waveform")
                        Text("Voice AI")
                    }
                }
                .font(.caption2)
                .foregroundColor(.secondary)
                
                Text("© 2025 All Rights Reserved")
                    .font(.caption2)
                    .foregroundColor(.secondary.opacity(0.7))
            }
            .padding()
        }
    }
}

// Continue in Part 4...

// MARK: - Profile View
struct ProfileView: View {
    @EnvironmentObject var firebaseManager: FirebaseManager
    @EnvironmentObject var appModel: AppModel
    @State private var showingSignOutAlert = false
    @State private var showingDeleteAccountAlert = false
    
    var body: some View {
        NavigationView {
            List {
                profileSection
                statsSection
                settingsSection
                aboutSection
                dangerZoneSection
            }
            .navigationTitle("โปรไฟล์")
            .alert("ออกจากระบบ", isPresented: $showingSignOutAlert) {
                Button("ยกเลิก", role: .cancel) {}
                Button("ออกจากระบบ", role: .destructive) {
                    handleSignOut()
                }
            } message: {
                Text("คุณต้องการออกจากระบบหรือไม่?")
            }
        }
    }
    
    private var profileSection: some View {
        Section {
            HStack(spacing: 15) {
                ZStack {
                    Circle()
                        .fill(
                            LinearGradient(
                                colors: [Color(hex: "10B981"), Color(hex: "34D399")],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            )
                        )
                        .frame(width: 70, height: 70)
                    
                    Text(firebaseManager.userProfile?.displayName.prefix(1).uppercased() ?? "U")
                        .font(.title)
                        .fontWeight(.bold)
                        .foregroundColor(.white)
                }
                
                VStack(alignment: .leading, spacing: 4) {
                    Text(firebaseManager.userProfile?.displayName ?? "ผู้ใช้")
                        .font(.title3)
                        .fontWeight(.semibold)
                    
                    Text(firebaseManager.userProfile?.email ?? "")
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                    
                    HStack(spacing: 4) {
                        Image(systemName: "calendar")
                            .font(.caption2)
                        Text("สมาชิกตั้งแต่ \(formatDate(firebaseManager.userProfile?.createdAt ?? Date()))")
                            .font(.caption2)
                    }
                    .foregroundColor(.secondary)
                }
            }
            .padding(.vertical, 8)
        }
    }
    
    private var statsSection: some View {
        Section {
            HStack {
                Image(systemName: "chart.bar.fill")
                    .foregroundColor(Color(hex: "3B82F6"))
                Text("จำนวนการวิเคราะห์")
                Spacer()
                Text("\(firebaseManager.userProfile?.analysisCount ?? 0)")
                    .fontWeight(.semibold)
                    .foregroundColor(Color(hex: "10B981"))
            }
            
            HStack {
                Image(systemName: "leaf.fill")
                    .foregroundColor(Color(hex: "10B981"))
                Text("พืชที่วิเคราะห์")
                Spacer()
                Text("\(appModel.analysisHistory.count)")
                    .fontWeight(.semibold)
            }
        } header: {
            Text("สถิติการใช้งาน")
        }
    }
    
    private var settingsSection: some View {
        Section {
            NavigationLink(destination: AnalysisModeSettingsView()) {
                HStack {
                    Image(systemName: "sparkles")
                        .foregroundColor(Color(hex: "F59E0B"))
                    Text("โหมดการวิเคราะห์")
                }
            }
            
            NavigationLink(destination: NotificationSettingsView()) {
                HStack {
                    Image(systemName: "bell.fill")
                        .foregroundColor(Color(hex: "EF4444"))
                    Text("การแจ้งเตือน")
                }
            }
            
            NavigationLink(destination: LocationSettingsView()) {
                HStack {
                    Image(systemName: "location.fill")
                        .foregroundColor(Color(hex: "3B82F6"))
                    Text("ตำแหน่ง")
                }
            }
        } header: {
            Text("การตั้งค่า")
        }
    }
    
    private var aboutSection: some View {
        Section {
            NavigationLink(destination: PrivacyPolicyView()) {
                HStack {
                    Image(systemName: "lock.shield.fill")
                        .foregroundColor(Color(hex: "8B5CF6"))
                    Text("นโยบายความเป็นส่วนตัว")
                }
            }
            
            NavigationLink(destination: TermsOfServiceView()) {
                HStack {
                    Image(systemName: "doc.text.fill")
                        .foregroundColor(Color(hex: "06B6D4"))
                    Text("เงื่อนไขการใช้งาน")
                }
            }
            
            HStack {
                Image(systemName: "info.circle.fill")
                    .foregroundColor(Color(hex: "10B981"))
                Text("เวอร์ชัน")
                Spacer()
                Text("1.0.0")
                    .foregroundColor(.secondary)
            }
        } header: {
            Text("เกี่ยวกับ")
        }
    }
    
    private var dangerZoneSection: some View {
        Section {
            Button(action: { showingSignOutAlert = true }) {
                HStack {
                    Image(systemName: "arrow.right.square.fill")
                        .foregroundColor(Color(hex: "F97316"))
                    Text("ออกจากระบบ")
                        .foregroundColor(Color(hex: "F97316"))
                }
            }
        } header: {
            Text("อื่นๆ")
        }
    }
    
    private func handleSignOut() {
        do {
            try firebaseManager.signOut()
        } catch {
            print("Error signing out: \(error)")
        }
    }
    
    private func formatDate(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "MMM yyyy"
        formatter.locale = Locale(identifier: "th_TH")
        return formatter.string(from: date)
    }
}

// MARK: - Settings Views
struct AnalysisModeSettingsView: View {
    @EnvironmentObject var appModel: AppModel
    
    var body: some View {
        List {
            ForEach(AppModel.AnalysisMode.allCases, id: \.self) { mode in
                Button(action: {
                    appModel.setAnalysisMode(mode)
                }) {
                    HStack {
                        Image(systemName: mode.icon)
                            .foregroundColor(Color(hex: "10B981"))
                        
                        VStack(alignment: .leading, spacing: 4) {
                            Text(mode.rawValue)
                                .font(.headline)
                                .foregroundColor(.primary)
                            
                            Text(mode.description)
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                        
                        Spacer()
                        
                        if appModel.analysisMode == mode {
                            Image(systemName: "checkmark.circle.fill")
                                .foregroundColor(Color(hex: "10B981"))
                        }
                    }
                }
            }
        }
        .navigationTitle("โหมดการวิเคราะห์")
    }
}

struct NotificationSettingsView: View {
    @State private var analysisComplete = true
    @State private var dailyReminders = false
    @State private var newFeatures = true
    
    var body: some View {
        Form {
            Section {
                Toggle("การวิเคราะห์เสร็จสิ้น", isOn: $analysisComplete)
                Toggle("เตือนรายวัน", isOn: $dailyReminders)
                Toggle("ฟีเจอร์ใหม่", isOn: $newFeatures)
            } header: {
                Text("การแจ้งเตือน")
            } footer: {
                Text("รับการแจ้งเตือนเกี่ยวกับกิจกรรมสำคัญ")
            }
        }
        .navigationTitle("การแจ้งเตือน")
    }
}

struct LocationSettingsView: View {
    @EnvironmentObject var locationManager: LocationManager
    
    var body: some View {
        List {
            Section {
                HStack {
                    Text("สถานะ")
                    Spacer()
                    Text(locationStatus)
                        .foregroundColor(locationStatusColor)
                }
                
                HStack {
                    Text("ตำแหน่งปัจจุบัน")
                    Spacer()
                    Text(locationManager.locationString)
                        .foregroundColor(.secondary)
                }
            } header: {
                Text("ข้อมูลตำแหน่ง")
            } footer: {
                Text("ใช้ตำแหน่งเพื่อให้คำแนะนำที่เหมาะสมกับพื้นที่")
            }
            
            if locationManager.authorizationStatus == .denied {
                Section {
                    Button("เปิดการตั้งค่า") {
                        if let url = URL(string: UIApplication.openSettingsURLString) {
                            UIApplication.shared.open(url)
                        }
                    }
                } footer: {
                    Text("กรุณาเปิดใช้งานการเข้าถึงตำแหน่งในการตั้งค่า")
                }
            }
        }
        .navigationTitle("ตำแหน่ง")
    }
    
    private var locationStatus: String {
        switch locationManager.authorizationStatus {
        case .authorizedWhenInUse, .authorizedAlways:
            return "เปิดใช้งาน"
        case .denied:
            return "ปิดการใช้งาน"
        case .notDetermined:
            return "ยังไม่ได้ตั้งค่า"
        default:
            return "ไม่ทราบ"
        }
    }
    
    private var locationStatusColor: Color {
        switch locationManager.authorizationStatus {
        case .authorizedWhenInUse, .authorizedAlways:
            return Color(hex: "10B981")
        case .denied:
            return Color(hex: "EF4444")
        default:
            return Color(hex: "F59E0B")
        }
    }
}

struct PrivacyPolicyView: View {
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                Text("นโยบายความเป็นส่วนตัว")
                    .font(.title)
                    .fontWeight(.bold)
                
                Text("อัพเดทล่าสุด: มกราคม 2025")
                    .font(.caption)
                    .foregroundColor(.secondary)
                
                Group {
                    SectionText(title: "1. การเก็บรวบรวมข้อมูล", content: "เราเก็บรวบรวมข้อมูลที่จำเป็นเพื่อให้บริการวิเคราะห์โรคพืช รวมถึงรูปภาพพืช ข้อมูลตำแหน่ง และข้อมูลการใช้งาน")
                    
                    SectionText(title: "2. การใช้ข้อมูล", content: "ข้อมูลของคุณถูกใช้เพื่อปรับปรุงการวิเคราะห์ ให้คำแนะนำที่เหมาะสม และพัฒนาบริการ")
                    
                    SectionText(title: "3. ความปลอดภัย", content: "เราใช้ Firebase และเทคโนโลยีความปลอดภัยชั้นนำเพื่อปกป้องข้อมูลของคุณ")
                }
            }
            .padding()
        }
        .navigationTitle("นโยบายความเป็นส่วนตัว")
    }
}

struct TermsOfServiceView: View {
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                Text("เงื่อนไขการใช้งาน")
                    .font(.title)
                    .fontWeight(.bold)
                
                Text("อัพเดทล่าสุด: มกราคม 2025")
                    .font(.caption)
                    .foregroundColor(.secondary)
                
                Group {
                    SectionText(title: "1. การยอมรับเงื่อนไข", content: "การใช้งาน PlantPlan แสดงว่าคุณยอมรับเงื่อนไขการใช้งานทั้งหมด")
                    
                    SectionText(title: "2. การใช้งานที่เหมาะสม", content: "คุณตกลงที่จะใช้แอปพลิเคชันเพื่อวัตถุประสงค์ที่ถูกต้องตามกฎหมายเท่านั้น")
                    
                    SectionText(title: "3. ความรับผิดชอบ", content: "ผลการวิเคราะห์เป็นเพียงคำแนะนำ ควรปรึกษาผู้เชี่ยวชาญเพิ่มเติม")
                }
            }
            .padding()
        }
        .navigationTitle("เงื่อนไขการใช้งาน")
    }
}

struct SectionText: View {
    let title: String
    let content: String
    
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(.headline)
            
            Text(content)
                .font(.body)
                .foregroundColor(.secondary)
        }
    }
}

final class LocationManager: NSObject, ObservableObject, CLLocationManagerDelegate {
    @Published var authorizationStatus: CLAuthorizationStatus = .notDetermined
    @Published var locationString: String = "—"
    
    private let manager = CLLocationManager()
    
    override init() {
        super.init()
        manager.delegate = self
        authorizationStatus = manager.authorizationStatus
        manager.desiredAccuracy = kCLLocationAccuracyBest
        manager.startUpdatingLocation()
    }
    
    func request() {
        manager.requestWhenInUseAuthorization()
    }
    
    // Delegate updates
    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        authorizationStatus = manager.authorizationStatus
        if authorizationStatus == .authorizedWhenInUse || authorizationStatus == .authorizedAlways {
            manager.startUpdatingLocation()
        }
    }
    
    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let loc = locations.last else { return }
        let lat = String(format: "%.5f", loc.coordinate.latitude)
        let lon = String(format: "%.5f", loc.coordinate.longitude)
        locationString = "Lat: \(lat), Lon: \(lon)"
    }
    
    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        locationString = "Error: \(error.localizedDescription)"
    }
}

// MARK: - The missing view causing the error
struct LocationStatusCard: View {
    let location: String
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Current Location")
                .font(.headline)
            Text(location)
                .font(.body)
                .lineLimit(2)
                .minimumScaleFactor(0.8)
        }
        .padding()
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.ultraThinMaterial)
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .shadow(radius: 4, y: 2)
        .padding(.horizontal)
    }
}


// MARK: - Diagnosis View
struct DiagnosisView: View {
    @EnvironmentObject var appModel: AppModel
    @EnvironmentObject var locationManager: LocationManager
    @State private var showingImagePicker = false
    @State private var showingCamera = false
    @State private var selectedImage: UIImage?
    @State private var showingResult = false
    @State private var showingError = false
    @State private var errorMessage = ""
    
    var body: some View {
        NavigationView {
            ScrollView {
                VStack(spacing: 20) {
                    AnalysisModeCard()
                    imageSelectionSection
                    
                    if selectedImage != nil {
                        analyzeButton
                    }
                    
                    if locationManager.authorizationStatus == .authorizedWhenInUse ||
                       locationManager.authorizationStatus == .authorizedAlways {
                        LocationStatusCard(location: locationManager.locationString)
                    }
                    
                    APIStatusSection()
                }
                .padding(.vertical)
            }
            .navigationTitle("วิเคราะห์โรคพืช")
            .sheet(isPresented: $showingImagePicker) {
                ImagePicker(image: $selectedImage)
            }
            .fullScreenCover(isPresented: $showingCamera) {
                CameraView(image: $selectedImage)
            }
            .sheet(isPresented: $showingResult) {
                if let lastResult = appModel.analysisHistory.first {
                    ResultDetailView(result: lastResult)
                }
            }
            .alert("เกิดข้อผิดพลาด", isPresented: $showingError) {
                Button("ตกลง") {}
            } message: {
                Text(errorMessage)
            }
        }
    }
    
    private var imageSelectionSection: some View {
        VStack(spacing: 15) {
            if let image = selectedImage {
                selectedImageView(image)
            } else {
                imageSelectionPlaceholder
            }
        }
        .padding(.horizontal)
    }
    
    private func selectedImageView(_ image: UIImage) -> some View {
        VStack(spacing: 15) {
            Image(uiImage: image)
                .resizable()
                .aspectRatio(contentMode: .fit)
                .frame(maxHeight: 300)
                .cornerRadius(15)
                .overlay(
                    RoundedRectangle(cornerRadius: 15)
                        .stroke(Color(hex: "10B981"), lineWidth: 2)
                )
            
            Button("เปลี่ยนรูป") {
                selectedImage = nil
            }
            .font(.subheadline)
            .foregroundColor(Color(hex: "EF4444"))
        }
    }
    
    private var imageSelectionPlaceholder: some View {
        VStack(spacing: 20) {
            Image(systemName: "photo.on.rectangle.angled")
                .font(.system(size: 60))
                .foregroundColor(.gray)
            
            Text("เลือกหรือถ่ายภาพพืช")
                .font(.headline)
            
            HStack(spacing: 20) {
                Button(action: { showingCamera = true }) {
                    Label("ถ่ายภาพ", systemImage: "camera.fill")
                        .foregroundColor(.white)
                        .padding()
                        .frame(width: 140)
                        .background(Color(hex: "3B82F6"))
                        .cornerRadius(10)
                }
                
                Button(action: { showingImagePicker = true }) {
                    Label("เลือกรูป", systemImage: "photo.fill")
                        .foregroundColor(.white)
                        .padding()
                        .frame(width: 140)
                        .background(Color(hex: "10B981"))
                        .cornerRadius(10)
                }
            }
        }
        .frame(height: 250)
        .frame(maxWidth: .infinity)
        .background(Color(UIColor.secondarySystemGroupedBackground))
        .cornerRadius(15)
    }
    
    private var analyzeButton: some View {
        Button(action: startAnalysis) {
            HStack {
                if appModel.isAnalyzing {
                    ProgressView()
                        .progressViewStyle(CircularProgressViewStyle(tint: .white))
                } else {
                    Image(systemName: appModel.analysisMode.icon)
                    Text("วิเคราะห์ด้วย \(appModel.analysisMode.rawValue)")
                        .fontWeight(.semibold)
                }
            }
            .foregroundColor(.white)
            .frame(maxWidth: .infinity)
            .padding()
            .background(
                LinearGradient(
                    colors: [Color(hex: "10B981"), Color(hex: "34D399")],
                    startPoint: .leading,
                    endPoint: .trailing
                )
            )
            .cornerRadius(15)
            .disabled(appModel.isAnalyzing)
        }
        .padding(.horizontal)
    }
    
    private func startAnalysis() {
        guard let image = selectedImage else { return }
        
        appModel.isAnalyzing = true
        appModel.currentImage = image
        
        Task {
            do {
                let location = locationManager.locationString
                let result: DiagnosisResult
                
                switch appModel.analysisMode {
                case .gemini:
                    result = try await PlantDiseaseAnalyzer.shared.analyzeWithGemini(
                        image: image,
                        location: location
                    )
                case .deepseek:
                    result = try await PlantDiseaseAnalyzer.shared.analyzeWithDeepSeek(
                        image: image,
                        location: location
                    )
                }
                
                await MainActor.run {
                    appModel.saveAnalysis(result)
                    appModel.isAnalyzing = false
                    showingResult = true
                }
            } catch {
                await MainActor.run {
                    appModel.isAnalyzing = false
                    errorMessage = error.localizedDescription
                    showingError = true
                }
            }
        }
    }
}

struct AnalysisModeCard: View {
    @EnvironmentObject var appModel: AppModel
    
    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            Text("เลือกโหมดการวิเคราะห์")
                .font(.headline)
                .padding(.horizontal)
            
            VStack(spacing: 10) {
                ForEach(AppModel.AnalysisMode.allCases, id: \.self) { mode in
                    AnalysisModeRow(
                        mode: mode,
                        isSelected: appModel.analysisMode == mode,
                        action: { appModel.setAnalysisMode(mode) }
                    )
                }
            }
            .padding(.horizontal)
        }
    }
}

struct AnalysisModeRow: View {
    let mode: AppModel.AnalysisMode
    let isSelected: Bool
    let action: () -> Void
    
    var body: some View {
        Button(action: action) {
            HStack {
                Image(systemName: mode.icon)
                    .font(.title2)
                    .foregroundColor(isSelected ? .white : Color(hex: "10B981"))
                
                VStack(alignment: .leading) {
                    Text(mode.rawValue)
                        .font(.headline)
                        .foregroundColor(isSelected ? .white : .primary)
                    
                    Text(mode.description)
                        .font(.caption)
                        .foregroundColor(isSelected ? .white.opacity(0.8) : .secondary)
                }
                
                Spacer()
                
                if isSelected {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.title2)
                        .foregroundColor(.white)
                }
            }
            .padding()
            .background(
                isSelected ?
                LinearGradient(colors: [Color(hex: "10B981"), Color(hex: "34D399")], startPoint: .leading, endPoint: .trailing) :
                LinearGradient(colors: [Color(UIColor.secondarySystemGroupedBackground), Color(UIColor.secondarySystemGroupedBackground)], startPoint: .leading, endPoint: .trailing)
            )
            .cornerRadius(15)
        }
    }
}

struct APIStatusSection: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("สถานะระบบ")
                .font(.headline)
            
            VStack(spacing: 8) {
                APIStatusRow(name: "Gemini AI", isConfigured: !APIConfig.GEMINI_API_KEY.isEmpty)
                APIStatusRow(name: "DeepSeek Vision", isConfigured: !APIConfig.DEEPSEEK_API_KEY.isEmpty)
                APIStatusRow(name: "น้องกรีน Assistant", isConfigured: true)
                APIStatusRow(name: "Voice Chat", isConfigured: true)
                APIStatusRow(name: "Firebase Cloud", isConfigured: true)
            }
        }
        .padding()
        .background(Color(UIColor.secondarySystemGroupedBackground))
        .cornerRadius(15)
        .padding(.horizontal)
    }
}

struct APIStatusRow: View {
    let name: String
    let isConfigured: Bool
    
    var body: some View {
        HStack {
            Circle()
                .fill(isConfigured ? Color(hex: "10B981") : Color(hex: "EF4444"))
                .frame(width: 10, height: 10)
            
            Text(name)
                .font(.subheadline)
            
            Spacer()
            
            Text(isConfigured ? "พร้อมใช้งาน" : "ยังไม่ได้ตั้งค่า")
                .font(.caption)
                .foregroundColor(isConfigured ? Color(hex: "10B981") : Color(hex: "EF4444"))
        }
    }
}

// Continue in Part 5...

// MARK: - Live Camera View
struct LiveCameraView: View {
    @StateObject private var camera = CameraModel()
    @EnvironmentObject var appModel: AppModel
    @EnvironmentObject var locationManager: LocationManager
    @State private var isAnalyzing = false
    @State private var capturedImage: UIImage?
    @State private var showingResult = false
    
    var body: some View {
        NavigationView {
            ZStack {
                CameraPreview(camera: camera)
                    .ignoresSafeArea()
                
                VStack {
                    topOverlay
                    Spacer()
                    viewfinderOverlay
                    Spacer()
                    bottomControls
                }
            }
            .navigationBarHidden(true)
            .onAppear {
                camera.checkPermission()
            }
            .sheet(isPresented: $showingResult) {
                if let lastResult = appModel.analysisHistory.first {
                    ResultDetailView(result: lastResult)
                }
            }
        }
    }
    
    private var topOverlay: some View {
        HStack {
            flashButton
            Spacer()
            analysisModeIndicator
            Spacer()
            switchCameraButton
        }
        .padding()
    }
    
    private var flashButton: some View {
        Button(action: { camera.toggleFlash() }) {
            Image(systemName: camera.isFlashOn ? "bolt.fill" : "bolt.slash.fill")
                .font(.title2)
                .foregroundColor(.white)
                .padding()
                .background(Color.black.opacity(0.5))
                .clipShape(Circle())
        }
    }
    
    private var analysisModeIndicator: some View {
        HStack {
            Image(systemName: appModel.analysisMode.icon)
            Text(appModel.analysisMode.rawValue)
        }
        .font(.caption)
        .foregroundColor(.white)
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(Color.black.opacity(0.5))
        .cornerRadius(15)
    }
    
    private var switchCameraButton: some View {
        Button(action: { camera.switchCamera() }) {
            Image(systemName: "camera.rotate")
                .font(.title2)
                .foregroundColor(.white)
                .padding()
                .background(Color.black.opacity(0.5))
                .clipShape(Circle())
        }
    }
    
    private var viewfinderOverlay: some View {
        RoundedRectangle(cornerRadius: 20)
            .stroke(Color(hex: "10B981"), lineWidth: 3)
            .frame(width: 300, height: 300)
            .overlay(
                VStack {
                    if isAnalyzing {
                        ProgressView("วิเคราะห์ด้วย \(appModel.analysisMode.rawValue)...")
                            .foregroundColor(.white)
                            .padding()
                            .background(Color.black.opacity(0.7))
                            .cornerRadius(10)
                    }
                }
            )
    }
    
    private var bottomControls: some View {
        VStack(spacing: 20) {
            Text("จัดพืชให้อยู่ในกรอบ")
                .foregroundColor(.white)
                .padding(.horizontal, 20)
                .padding(.vertical, 10)
                .background(Color.black.opacity(0.5))
                .cornerRadius(20)
            
            Button(action: captureAndAnalyze) {
                ZStack {
                    Circle()
                        .fill(Color.white)
                        .frame(width: 70, height: 70)
                    
                    Circle()
                        .stroke(Color.white, lineWidth: 3)
                        .frame(width: 80, height: 80)
                }
            }
            .disabled(isAnalyzing)
        }
        .padding(.bottom, 30)
    }
    
    func captureAndAnalyze() {
        camera.takePicture { image in
            self.capturedImage = image
            self.isAnalyzing = true
            
            Task {
                do {
                    let location = locationManager.locationString
                    let result: DiagnosisResult
                    
                    switch appModel.analysisMode {
                    case .gemini:
                        result = try await PlantDiseaseAnalyzer.shared.analyzeWithGemini(
                            image: image,
                            location: location
                        )
                    case .deepseek:
                        result = try await PlantDiseaseAnalyzer.shared.analyzeWithDeepSeek(
                            image: image,
                            location: location
                        )
                    }
                    
                    await MainActor.run {
                        appModel.saveAnalysis(result)
                        isAnalyzing = false
                        showingResult = true
                    }
                } catch {
                    await MainActor.run {
                        isAnalyzing = false
                        appModel.lastError = error.localizedDescription
                    }
                }
            }
        }
    }
}

// MARK: - Camera Model
class CameraModel: NSObject, ObservableObject, AVCapturePhotoCaptureDelegate {
    @Published var session = AVCaptureSession()
    @Published var alert = false
    @Published var output = AVCapturePhotoOutput()
    @Published var preview: AVCaptureVideoPreviewLayer!
    @Published var isFlashOn = false
    
    private var device: AVCaptureDevice?
    private var input: AVCaptureDeviceInput?
    private var photoCompletion: ((UIImage) -> Void)?
    
    func checkPermission() {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            setUp()
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { granted in
                if granted {
                    DispatchQueue.main.async {
                        self.setUp()
                    }
                }
            }
        default:
            alert = true
        }
    }
    
    func setUp() {
        do {
            self.session.beginConfiguration()
            self.device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back)
            guard let device = self.device else { return }
            self.input = try AVCaptureDeviceInput(device: device)
            
            if self.session.canAddInput(self.input!) {
                self.session.addInput(self.input!)
            }
            
            if self.session.canAddOutput(self.output) {
                self.session.addOutput(self.output)
            }
            
            self.session.commitConfiguration()
            
            DispatchQueue.global(qos: .background).async {
                self.session.startRunning()
            }
        } catch {
            print(error.localizedDescription)
        }
    }
    
    func takePicture(completion: @escaping (UIImage) -> Void) {
        self.photoCompletion = completion
        DispatchQueue.global(qos: .background).async {
            self.output.capturePhoto(with: AVCapturePhotoSettings(), delegate: self)
        }
    }
    
    func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto, error: Error?) {
        if let error = error {
            print(error.localizedDescription)
            return
        }
        
        guard let imageData = photo.fileDataRepresentation(),
              let image = UIImage(data: imageData) else { return }
        
        DispatchQueue.main.async {
            self.photoCompletion?(image)
        }
    }
    
    func toggleFlash() {
        guard let device = device else { return }
        
        if device.hasTorch {
            do {
                try device.lockForConfiguration()
                
                if device.torchMode == .on {
                    device.torchMode = .off
                    isFlashOn = false
                } else {
                    try device.setTorchModeOn(level: 1.0)
                    isFlashOn = true
                }
                
                device.unlockForConfiguration()
            } catch {
                print(error.localizedDescription)
            }
        }
    }
    
    func switchCamera() {
        session.beginConfiguration()
        
        guard let currentInput = input else { return }
        session.removeInput(currentInput)
        
        let newPosition: AVCaptureDevice.Position = device?.position == .back ? .front : .back
        device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: newPosition)
        
        guard let newDevice = device else { return }
        
        do {
            input = try AVCaptureDeviceInput(device: newDevice)
            if session.canAddInput(input!) {
                session.addInput(input!)
            }
        } catch {
            print(error.localizedDescription)
        }
        
        session.commitConfiguration()
    }
}

struct CameraPreview: UIViewRepresentable {
    @ObservedObject var camera: CameraModel
    
    func makeUIView(context: Context) -> UIView {
        let view = UIView(frame: UIScreen.main.bounds)
        
        camera.preview = AVCaptureVideoPreviewLayer(session: camera.session)
        camera.preview.frame = view.frame
        camera.preview.videoGravity = .resizeAspectFill
        view.layer.addSublayer(camera.preview)
        
        return view
    }
    
    func updateUIView(_ uiView: UIView, context: Context) {}
}

// MARK: - Voice Chat View
struct VoiceChatView: View {
    @EnvironmentObject var voiceAssistant: VoiceAssistantManager
    @EnvironmentObject var appModel: AppModel
    @State private var isProcessing = false
    @State private var responseText = ""
    @State private var animationScale: CGFloat = 1.0
    @State private var pulseAnimation = false
    
    var body: some View {
        NavigationView {
            ZStack {
                LinearGradient(
                    colors: [Color(hex: "10B981").opacity(0.1), Color(hex: "34D399").opacity(0.05)],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
                .ignoresSafeArea()
                
                VStack(spacing: 30) {
                    voiceAssistantAvatar
                    transcribedTextSection
                    responseTextSection
                    Spacer()
                    voiceControlsSection
                }
            }
            .navigationTitle("Voice Chat")
            .navigationBarTitleDisplayMode(.inline)
            .onAppear(perform: setupView)
            .onChange(of: voiceAssistant.transcribedText, perform: handleTranscribedText)
        }
    }
    
    private var voiceAssistantAvatar: some View {
        VStack(spacing: 20) {
            ZStack {
                if voiceAssistant.isListening || voiceAssistant.isSpeaking {
                    ForEach(0..<3) { index in
                        Circle()
                            .stroke(Color(hex: "10B981").opacity(0.3), lineWidth: 2)
                            .frame(width: 200 + CGFloat(index * 40), height: 200 + CGFloat(index * 40))
                            .scaleEffect(pulseAnimation ? 1.2 : 0.8)
                            .opacity(pulseAnimation ? 0 : 0.7)
                            .animation(
                                Animation.easeInOut(duration: 1.5)
                                    .repeatForever()
                                    .delay(Double(index) * 0.3),
                                value: pulseAnimation
                            )
                    }
                }
                
                Circle()
                    .fill(avatarGradient)
                    .frame(width: 200, height: 200)
                    .scaleEffect(animationScale)
                    .overlay(
                        Image(systemName: avatarIcon)
                            .font(.system(size: 60))
                            .foregroundColor(.white)
                            .scaleEffect(voiceAssistant.isListening || voiceAssistant.isSpeaking ? 1.2 : 1.0)
                            .animation(.easeInOut(duration: 0.3), value: voiceAssistant.isListening || voiceAssistant.isSpeaking)
                    )
            }
            
            Text(getStatusText())
                .font(.title2)
                .fontWeight(.medium)
                .foregroundColor(getStatusColor())
                .multilineTextAlignment(.center)
        }
    }
    
    private var avatarGradient: LinearGradient {
        let colors = voiceAssistant.isListening ? [Color(hex: "EF4444"), Color(hex: "F87171")] :
                    voiceAssistant.isSpeaking ? [Color(hex: "3B82F6"), Color(hex: "60A5FA")] :
                    [Color(hex: "10B981"), Color(hex: "34D399")]
        
        return LinearGradient(colors: colors, startPoint: .topLeading, endPoint: .bottomTrailing)
    }
    
    private var avatarIcon: String {
        voiceAssistant.isListening ? "mic.fill" :
        voiceAssistant.isSpeaking ? "speaker.wave.2.fill" :
        "leaf.fill"
    }
    
    @ViewBuilder
    private var transcribedTextSection: some View {
        if !voiceAssistant.transcribedText.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                Text("คุณพูดว่า:")
                    .font(.caption)
                    .foregroundColor(.secondary)
                
                Text(voiceAssistant.transcribedText)
                    .font(.body)
                    .padding()
                    .background(Color.white)
                    .cornerRadius(15)
                    .shadow(radius: 2)
            }
            .padding(.horizontal)
        }
    }
    
    @ViewBuilder
    private var responseTextSection: some View {
        if !responseText.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                Text("น้องกรีนตอบ:")
                    .font(.caption)
                    .foregroundColor(.secondary)
                
                Text(responseText)
                    .font(.body)
                    .padding()
                    .background(Color(hex: "10B981").opacity(0.1))
                    .cornerRadius(15)
                    .shadow(radius: 2)
            }
            .padding(.horizontal)
        }
    }
    
    private var voiceControlsSection: some View {
        VStack(spacing: 20) {
            Button(action: toggleVoiceRecording) {
                ZStack {
                    Circle()
                        .fill(voiceButtonGradient)
                        .frame(width: 80, height: 80)
                        .scaleEffect(voiceAssistant.isListening ? 1.1 : 1.0)
                        .animation(.easeInOut(duration: 0.2), value: voiceAssistant.isListening)
                    
                    Image(systemName: voiceAssistant.isListening ? "stop.fill" : "mic.fill")
                        .font(.system(size: 35))
                        .foregroundColor(.white)
                }
            }
            .disabled(isProcessing)
            
            Text(voiceAssistant.isListening ? "แตะเพื่อหยุดฟัง" : "แตะเพื่อพูด")
                .font(.subheadline)
                .foregroundColor(.secondary)
            
            if voiceAssistant.isSpeaking {
                Button(action: { voiceAssistant.stopSpeaking() }) {
                    Image(systemName: "speaker.slash.fill")
                        .font(.title2)
                        .foregroundColor(Color(hex: "EF4444"))
                        .padding()
                        .background(Color.white)
                        .clipShape(Circle())
                        .shadow(radius: 2)
                }
            }
        }
        .padding(.bottom, 50)
    }
    
    private var voiceButtonGradient: LinearGradient {
        let colors = voiceAssistant.isListening ? [Color(hex: "EF4444"), Color(hex: "F87171")] : [Color(hex: "10B981"), Color(hex: "34D399")]
        return LinearGradient(colors: colors, startPoint: .top, endPoint: .bottom)
    }
    
    private func setupView() {
        pulseAnimation = true
        withAnimation(.easeInOut(duration: 2.0).repeatForever(autoreverses: true)) {
            animationScale = 1.05
        }
    }
    
    private func handleTranscribedText(_ newText: String) {
        if !newText.isEmpty && !voiceAssistant.isListening {
            processVoiceInput(newText)
        }
    }
    
    private func getStatusText() -> String {
        if isProcessing {
            return "กำลังประมวลผล..."
        } else if voiceAssistant.isListening {
            return "กำลังฟัง...\nพูดได้เลยค่ะ"
        } else if voiceAssistant.isSpeaking {
            return "น้องกรีนกำลังตอบ..."
        } else {
            return "สวัสดีค่ะ! หนูน้องกรีน\nแตะไมโครโฟนเพื่อสนทนา"
        }
    }
    
    private func getStatusColor() -> Color {
        if isProcessing {
            return Color(hex: "F59E0B")
        } else if voiceAssistant.isListening {
            return Color(hex: "EF4444")
        } else if voiceAssistant.isSpeaking {
            return Color(hex: "3B82F6")
        } else {
            return Color(hex: "10B981")
        }
    }
    
    private func toggleVoiceRecording() {
        if voiceAssistant.isListening {
            voiceAssistant.stopListening()
        } else {
            responseText = ""
            voiceAssistant.startListening()
        }
    }
    
    private func processVoiceInput(_ text: String) {
        isProcessing = true
        
        let userMessage = ChatMessage(text: text, isUser: true, isVoiceMessage: true)
        appModel.chatMessages.append(userMessage)
        
        Task {
            do {
                let response = try await AIAssistantService.shared.sendMessage(text)
                
                await MainActor.run {
                    let botMessage = ChatMessage(text: response, isUser: false, isVoiceMessage: true)
                    appModel.chatMessages.append(botMessage)
                    responseText = response
                    isProcessing = false
                    voiceAssistant.speak(response)
                }
            } catch {
                await MainActor.run {
                    let errorMessage = ChatMessage(
                        text: "ขออภัยค่ะพี่ ตอนนี้หนูมีปัญหาในการตอบกลับ กรุณาลองใหม่อีกครั้งนะคะ",
                        isUser: false,
                        isVoiceMessage: true
                    )
                    appModel.chatMessages.append(errorMessage)
                    responseText = errorMessage.text
                    isProcessing = false
                    voiceAssistant.speak(errorMessage.text)
                }
            }
        }
    }
}

// MARK: - Chat Assistant View
struct ChatAssistantView: View {
    @EnvironmentObject var appModel: AppModel
    @EnvironmentObject var voiceAssistant: VoiceAssistantManager
    @State private var messageText = ""
    @State private var isTyping = false
    @State private var scrollProxy: ScrollViewProxy?
    
    var body: some View {
        NavigationView {
            VStack(spacing: 0) {
                chatHeader
                chatScrollView
                chatInputSection
            }
            .navigationBarHidden(true)
        }
    }
    
    private var chatHeader: some View {
        HStack(spacing: 15) {
            ZStack {
                Circle()
                    .fill(
                        LinearGradient(
                            colors: [Color(hex: "10B981"), Color(hex: "34D399")],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
                    .frame(width: 45, height: 45)
                
                Image(systemName: "leaf.fill")
                    .font(.title3)
                    .foregroundColor(.white)
            }
            
            VStack(alignment: .leading, spacing: 2) {
                HStack {
                    Text("น้องกรีน")
                        .font(.headline)
                        .fontWeight(.semibold)
                    
                    Circle()
                        .fill(Color(hex: "10B981"))
                        .frame(width: 8, height: 8)
                }
                
                Text("AI ผู้ช่วยด้านการเกษตร • ออนไลน์")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            
            Spacer()
            
            Button(action: { appModel.currentTab = 3 }) {
                Image(systemName: "waveform")
                    .font(.caption)
                    .foregroundColor(Color(hex: "3B82F6"))
                    .padding(8)
                    .background(Color(UIColor.secondarySystemGroupedBackground))
                    .clipShape(Circle())
            }
            
            Button(action: clearChat) {
                Image(systemName: "trash")
                    .font(.caption)
                    .foregroundColor(.gray)
                    .padding(8)
                    .background(Color(UIColor.secondarySystemGroupedBackground))
                    .clipShape(Circle())
            }
        }
        .padding()
        .background(Color(UIColor.systemBackground))
        .shadow(color: Color.black.opacity(0.05), radius: 5, x: 0, y: 2)
    }
    
    private var chatScrollView: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(spacing: 12) {
                    ForEach(appModel.chatMessages) { message in
                        MessageBubbleView(message: message)
                            .id(message.id)
                    }
                    
                    if isTyping {
                        HStack {
                            TypingBubble()
                            Spacer()
                        }
                        .padding(.horizontal)
                        .id("typing")
                    }
                }
                .padding(.vertical, 10)
            }
            .onAppear {
                scrollProxy = proxy
            }
            .onChange(of: appModel.chatMessages.count) { _ in
                withAnimation(.easeOut(duration: 0.3)) {
                    proxy.scrollTo(appModel.chatMessages.last?.id, anchor: .bottom)
                }
            }
            .onChange(of: isTyping) { typing in
                if typing {
                    withAnimation(.easeOut(duration: 0.3)) {
                        proxy.scrollTo("typing", anchor: .bottom)
                    }
                }
            }
        }
        .background(Color(UIColor.systemGroupedBackground))
    }
    
    private var chatInputSection: some View {
        HStack(spacing: 12) {
            HStack {
                TextField("ถามน้องกรีนได้เลยค่ะ...", text: $messageText)
                    .font(.body)
                
                if !messageText.isEmpty {
                    Button(action: { messageText = "" }) {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundColor(.gray.opacity(0.6))
                            .font(.caption)
                    }
                }
            }
            .padding(.horizontal, 15)
            .padding(.vertical, 10)
            .background(Color(UIColor.secondarySystemGroupedBackground))
            .cornerRadius(25)
            
            Button(action: sendMessage) {
                ZStack {
                    Circle()
                        .fill(sendButtonGradient)
                        .frame(width: 40, height: 40)
                    
                    Image(systemName: "paperplane.fill")
                        .foregroundColor(.white)
                        .font(.system(size: 16))
                        .rotationEffect(.degrees(45))
                }
            }
            .disabled(messageText.isEmpty || isTyping)
            .scaleEffect(messageText.isEmpty || isTyping ? 0.95 : 1.0)
            .animation(.spring(response: 0.3), value: messageText.isEmpty)
        }
        .padding(.horizontal)
        .padding(.vertical, 10)
        .background(Color(UIColor.systemBackground))
    }
    
    private var sendButtonGradient: LinearGradient {
        if messageText.isEmpty || isTyping {
            return LinearGradient(
                colors: [Color.gray.opacity(0.3), Color.gray.opacity(0.3)],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
        } else {
            return LinearGradient(
                colors: [Color(hex: "10B981"), Color(hex: "34D399")],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
        }
    }
    
    func sendMessage() {
        let userMessage = ChatMessage(text: messageText, isUser: true)
        appModel.chatMessages.append(userMessage)
        
        let query = messageText
        messageText = ""
        isTyping = true
        
        Task {
            do {
                let response = try await AIAssistantService.shared.sendMessage(query)
                
                await MainActor.run {
                    withAnimation(.easeIn(duration: 0.3)) {
                        let botMessage = ChatMessage(text: response, isUser: false)
                        appModel.chatMessages.append(botMessage)
                        isTyping = false
                    }
                }
            } catch {
                await MainActor.run {
                    let errorMessage = ChatMessage(
                        text: "ขออภัยค่ะพี่ ตอนนี้หนูมีปัญหาในการตอบกลับ กรุณาลองใหม่อีกครั้งนะคะ",
                        isUser: false
                    )
                    appModel.chatMessages.append(errorMessage)
                    isTyping = false
                }
            }
        }
    }
    
    func clearChat() {
        appModel.chatMessages = [
            ChatMessage(
                text: "สวัสดีค่ะ! หนูชื่อน้องกรีน ผู้ช่วย AI ด้านการเกษตรของพี่ค่ะ พร้อมให้คำปรึกษาเรื่องพืชทุกเมื่อค่ะ",
                isUser: false
            )
        ]
    }
}

struct MessageBubbleView: View {
    let message: ChatMessage
    
    var body: some View {
        HStack(alignment: .bottom, spacing: 8) {
            if message.isUser {
                Spacer(minLength: 60)
                messageContent
            } else {
                ZStack {
                    Circle()
                        .fill(Color(hex: "10B981").opacity(0.1))
                        .frame(width: 30, height: 30)
                    
                    Image(systemName: "leaf.fill")
                        .font(.caption)
                        .foregroundColor(Color(hex: "10B981"))
                }
                messageContent
                Spacer(minLength: 60)
            }
        }
        .padding(.horizontal)
    }
    
    private var messageContent: some View {
        VStack(alignment: message.isUser ? .trailing : .leading, spacing: 4) {
            HStack {
                Text(message.text)
                    .font(.body)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .background(messageBackground)
                    .foregroundColor(message.isUser ? .white : .primary)
                    .cornerRadius(20)
                    .overlay(
                        RoundedRectangle(cornerRadius: 20)
                            .stroke(message.isUser ? Color.clear : Color.gray.opacity(0.1), lineWidth: 1)
                    )
                
                if message.isVoiceMessage {
                    Image(systemName: "waveform")
                        .font(.caption2)
                        .foregroundColor(message.isUser ? Color(hex: "10B981") : Color(hex: "3B82F6"))
                }
            }
            
            Text(formatTime(message.timestamp))
                .font(.caption2)
                .foregroundColor(.secondary)
                .padding(.horizontal, 5)
        }
        .frame(maxWidth: 280, alignment: message.isUser ? .trailing : .leading)
    }
    
    private var messageBackground: some View {
        Group {
            if message.isUser {
                LinearGradient(
                    colors: [Color(hex: "10B981"), Color(hex: "34D399")],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
            } else {
                LinearGradient(
                    colors: [Color(UIColor.secondarySystemGroupedBackground), Color(UIColor.secondarySystemGroupedBackground)],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
            }
        }
    }
    
    func formatTime(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.timeStyle = .short
        formatter.locale = Locale(identifier: "th_TH")
        return formatter.string(from: date)
    }
}

struct TypingBubble: View {
    @State private var animationOffset: CGFloat = 0
    
    var body: some View {
        HStack(spacing: 4) {
            ForEach(0..<3) { index in
                Circle()
                    .fill(Color.gray.opacity(0.6))
                    .frame(width: 8, height: 8)
                    .offset(y: animationOffset)
                    .animation(
                        Animation.easeInOut(duration: 0.5)
                            .repeatForever()
                            .delay(Double(index) * 0.15),
                        value: animationOffset
                    )
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 15)
        .background(Color(UIColor.secondarySystemGroupedBackground))
        .cornerRadius(20)
        .onAppear {
            animationOffset = -5
        }
    }
}

// Continue in Part 6 for History and Result Detail Views...

// MARK: - History View
struct HistoryView: View {
    @EnvironmentObject var appModel: AppModel
    @EnvironmentObject var firebaseManager: FirebaseManager
    @State private var selectedResult: DiagnosisResult?
    @State private var showingDeleteAlert = false
    @State private var resultToDelete: DiagnosisResult?
    @State private var searchText = ""
    
    var body: some View {
        NavigationView {
            Group {
                if appModel.analysisHistory.isEmpty {
                    EmptyHistoryView()
                } else {
                    historyList
                }
            }
            .navigationTitle("ประวัติการวิเคราะห์")
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    if !appModel.analysisHistory.isEmpty {
                        Menu {
                            Button(action: { /* Sort by date */ }) {
                                Label("เรียงตามวันที่", systemImage: "calendar")
                            }
                            Button(action: { /* Sort by plant */ }) {
                                Label("เรียงตามพืช", systemImage: "leaf")
                            }
                            Button(action: { /* Filter */ }) {
                                Label("กรอง", systemImage: "line.3.horizontal.decrease.circle")
                            }
                        } label: {
                            Image(systemName: "ellipsis.circle")
                        }
                    }
                }
            }
            .searchable(text: $searchText, prompt: "ค้นหาพืชหรือโรค")
        }
    }
    
    private var historyList: some View {
        List {
            ForEach(filteredHistory) { result in
                HistoryRow(result: result)
                    .contentShape(Rectangle())
                    .onTapGesture {
                        selectedResult = result
                    }
                    .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                        Button(role: .destructive) {
                            resultToDelete = result
                            showingDeleteAlert = true
                        } label: {
                            Label("ลบ", systemImage: "trash")
                        }
                        
                        Button {
                            shareResult(result)
                        } label: {
                            Label("แชร์", systemImage: "square.and.arrow.up")
                        }
                        .tint(Color(hex: "3B82F6"))
                    }
            }
        }
        .listStyle(.plain)
        .sheet(item: $selectedResult) { result in
            ResultDetailView(result: result)
        }
        .alert("ลบการวิเคราะห์", isPresented: $showingDeleteAlert) {
            Button("ยกเลิก", role: .cancel) {}
            Button("ลบ", role: .destructive) {
                if let result = resultToDelete {
                    appModel.deleteAnalysis(result)
                }
            }
        } message: {
            Text("คุณต้องการลบการวิเคราะห์นี้หรือไม่?")
        }
    }
    
    private var filteredHistory: [DiagnosisResult] {
        if searchText.isEmpty {
            return appModel.analysisHistory
        }
        return appModel.analysisHistory.filter { result in
            result.plantName.localizedCaseInsensitiveContains(searchText) ||
            result.disease.nameTH.localizedCaseInsensitiveContains(searchText)
        }
    }
    
    private func shareResult(_ result: DiagnosisResult) {
        var shareText = """
        📱 PlantPlan - ผลวิเคราะห์โรคพืช
        
        🌱 พืช: \(result.plantName)
        🦠 โรค: \(result.disease.nameTH)
        ⚠️ ความรุนแรง: \(result.severity)
        📊 ความมั่นใจ: \(Int(result.confidence * 100))%
        """
        
        if let location = result.location {
            shareText += "\n📍 พื้นที่: \(location)"
        }
        
        shareText += "\n\n🔬 วิเคราะห์โดย: \(result.source)"
        shareText += "\n📲 PlantPlan by SPU AIPreneur Team"
        
        let activityVC = UIActivityViewController(
            activityItems: [shareText],
            applicationActivities: nil
        )
        
        if let windowScene = UIApplication.shared.connectedScenes.first as? UIWindowScene,
           let window = windowScene.windows.first {
            window.rootViewController?.present(activityVC, animated: true)
        }
    }
}

struct EmptyHistoryView: View {
    @EnvironmentObject var appModel: AppModel
    
    var body: some View {
        VStack(spacing: 20) {
            Image(systemName: "clock.arrow.circlepath")
                .font(.system(size: 60))
                .foregroundColor(.gray)
            
            Text("ยังไม่มีประวัติ")
                .font(.title3)
                .fontWeight(.medium)
            
            Text("เริ่มวิเคราะห์เพื่อบันทึกประวัติ")
                .font(.subheadline)
                .foregroundColor(.secondary)
            
            Button(action: { appModel.currentTab = 1 }) {
                Text("เริ่มวิเคราะห์")
                    .foregroundColor(.white)
                    .padding(.horizontal, 30)
                    .padding(.vertical, 12)
                    .background(
                        LinearGradient(
                            colors: [Color(hex: "10B981"), Color(hex: "34D399")],
                            startPoint: .leading,
                            endPoint: .trailing
                        )
                    )
                    .cornerRadius(25)
            }
        }
        .navigationTitle("ประวัติการวิเคราะห์")
    }
}

struct HistoryRow: View {
    let result: DiagnosisResult
    
    var body: some View {
        HStack(spacing: 12) {
            resultThumbnail
            resultInfo
            Spacer()
            Image(systemName: "chevron.right")
                .font(.caption)
                .foregroundColor(.secondary)
        }
        .padding(.vertical, 8)
    }
    
    @ViewBuilder
    private var resultThumbnail: some View {
        if let imageData = result.imageData,
           let uiImage = UIImage(data: imageData) {
            Image(uiImage: uiImage)
                .resizable()
                .aspectRatio(contentMode: .fill)
                .frame(width: 70, height: 70)
                .clipShape(RoundedRectangle(cornerRadius: 12))
        } else {
            RoundedRectangle(cornerRadius: 12)
                .fill(Color(hex: "10B981").opacity(0.1))
                .frame(width: 70, height: 70)
                .overlay(
                    Image(systemName: "leaf")
                        .foregroundColor(Color(hex: "10B981"))
                )
        }
    }
    
    private var resultInfo: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(result.plantName)
                .font(.headline)
            
            Text(result.disease.nameTH)
                .font(.subheadline)
                .foregroundColor(.secondary)
                .lineLimit(1)
            
            HStack(spacing: 12) {
                Label(result.severity, systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundColor(severityColor(result.severity))
                
                Text("\(Int(result.confidence * 100))%")
                    .font(.caption)
                    .fontWeight(.bold)
                    .foregroundColor(Color(hex: "3B82F6"))
            }
            
            HStack {
                Image(systemName: result.source.contains("DeepSeek") ? "brain.head.profile" : "sparkles")
                    .font(.caption2)
                Text(result.source)
                    .font(.caption2)
                    .lineLimit(1)
                
                if let location = result.location {
                    Spacer()
                    Image(systemName: "location")
                        .font(.caption2)
                    Text(location)
                        .font(.caption2)
                        .lineLimit(1)
                }
            }
            .foregroundColor(.secondary)
            
            Text(formatDate(result.timestamp))
                .font(.caption2)
                .foregroundColor(.secondary)
        }
    }
    
    func formatDate(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        formatter.locale = Locale(identifier: "th_TH")
        return formatter.string(from: date)
    }
    
    func severityColor(_ severity: String) -> Color {
        switch severity {
        case "เบา": return Color(hex: "F59E0B")
        case "ปานกลาง": return Color(hex: "F97316")
        case "รุนแรง": return Color(hex: "EF4444")
        default: return Color(hex: "10B981")
        }
    }
}

// MARK: - Result Detail View
struct ResultDetailView: View {
    let result: DiagnosisResult
    @State private var expandedSections = Set<String>()
    @Environment(\.dismiss) var dismiss
    
    var body: some View {
        NavigationView {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    resultImage
                    ResultHeaderSection(result: result)
                    
                    if let location = result.location {
                        locationInfo(location)
                    }
                    
                    DiseaseInfoSection(disease: result.disease, severity: result.severity)
                    symptomsSection
                    TreatmentSection(treatments: result.treatments, expandedSections: $expandedSections)
                    preventionSection
                }
                .padding()
            }
            .navigationTitle("ผลการวิเคราะห์")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button(action: shareResult) {
                        Image(systemName: "square.and.arrow.up")
                    }
                }
                
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("ปิด") {
                        dismiss()
                    }
                }
            }
        }
    }
    
    @ViewBuilder
    private var resultImage: some View {
        if let imageData = result.imageData,
           let uiImage = UIImage(data: imageData) {
            Image(uiImage: uiImage)
                .resizable()
                .aspectRatio(contentMode: .fit)
                .frame(maxHeight: 250)
                .cornerRadius(15)
        }
    }
    
    private func locationInfo(_ location: String) -> some View {
        HStack {
            Image(systemName: "location.fill")
                .foregroundColor(Color(hex: "3B82F6"))
            Text("วิเคราะห์ที่: \(location)")
                .font(.caption)
                .foregroundColor(.secondary)
        }
    }
    
    private var symptomsSection: some View {
        ExpandableSection(
            title: "อาการที่พบ",
            icon: "list.bullet.clipboard",
            items: result.symptoms,
            isExpanded: expandedSections.contains("symptoms")
        ) {
            toggleSection("symptoms")
        }
    }
    
    private var preventionSection: some View {
        ExpandableSection(
            title: "การป้องกัน",
            icon: "shield.checkered",
            items: result.prevention,
            isExpanded: expandedSections.contains("prevention")
        ) {
            toggleSection("prevention")
        }
    }
    
    private func toggleSection(_ section: String) {
        if expandedSections.contains(section) {
            expandedSections.remove(section)
        } else {
            expandedSections.insert(section)
        }
    }
    
    private func shareResult() {
        var shareText = """
        📱 PlantPlan - ผลวิเคราะห์โรคพืช
        
        🌱 พืช: \(result.plantName)
        🦠 โรค: \(result.disease.nameTH)
        ⚠️ ความรุนแรง: \(result.severity)
        📊 ความมั่นใจ: \(Int(result.confidence * 100))%
        """
        
        if let location = result.location {
            shareText += "\n📍 พื้นที่: \(location)"
        }
        
        shareText += "\n\n🔬 วิเคราะห์โดย: \(result.source)"
        shareText += "\n📲 PlantPlan by SPU AIPreneur Team"
        
        let activityVC = UIActivityViewController(
            activityItems: [shareText],
            applicationActivities: nil
        )
        
        if let windowScene = UIApplication.shared.connectedScenes.first as? UIWindowScene,
           let window = windowScene.windows.first {
            window.rootViewController?.present(activityVC, animated: true)
        }
    }
}

struct ResultHeaderSection: View {
    let result: DiagnosisResult
    
    var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: 5) {
                Text(result.plantName)
                    .font(.title2)
                    .fontWeight(.bold)
                
                HStack {
                    Image(systemName: result.source.contains("DeepSeek") ? "brain.head.profile" : "sparkles")
                        .font(.caption2)
                    Text("วิเคราะห์โดย \(result.source)")
                        .font(.caption)
                }
                .foregroundColor(.secondary)
            }
            
            Spacer()
            
            VStack {
                Text("\(Int(result.confidence * 100))%")
                    .font(.title)
                    .fontWeight(.bold)
                    .foregroundColor(Color(hex: "3B82F6"))
                
                Text("ความมั่นใจ")
                    .font(.caption2)
                    .foregroundColor(.secondary)
            }
        }
        .padding()
        .background(Color(UIColor.secondarySystemGroupedBackground))
        .cornerRadius(15)
    }
}

struct DiseaseInfoSection: View {
    let disease: DiseaseInfo
    let severity: String
    
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("ข้อมูลโรค", systemImage: "info.circle.fill")
                .font(.headline)
                .foregroundColor(Color(hex: "EF4444"))
            
            VStack(alignment: .leading, spacing: 8) {
                InfoRow(label: "ชื่อไทย:", value: disease.nameTH)
                InfoRow(label: "ชื่ออังกฤษ:", value: disease.nameEN)
                InfoRow(label: "เชื้อสาเหตุ:", value: disease.pathogen)
                
                HStack {
                    Text("ความรุนแรง:")
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                    
                    Text(severity)
                        .font(.subheadline)
                        .fontWeight(.medium)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 2)
                        .background(severityColor(severity).opacity(0.2))
                        .foregroundColor(severityColor(severity))
                        .cornerRadius(10)
                }
            }
            .padding()
            .background(Color.white)
            .cornerRadius(10)
        }
    }
    
    func severityColor(_ severity: String) -> Color {
        switch severity {
        case "เบา": return Color(hex: "F59E0B")
        case "ปานกลาง": return Color(hex: "F97316")
        case "รุนแรง": return Color(hex: "EF4444")
        default: return Color(hex: "10B981")
        }
    }
}

struct InfoRow: View {
    let label: String
    let value: String
    
    var body: some View {
        HStack(alignment: .top) {
            Text(label)
                .font(.subheadline)
                .foregroundColor(.secondary)
                .frame(width: 100, alignment: .leading)
            Text(value)
                .font(.subheadline)
                .fontWeight(.medium)
        }
    }
}

struct TreatmentSection: View {
    let treatments: TreatmentPlan
    @Binding var expandedSections: Set<String>
    
    var body: some View {
        VStack(spacing: 12) {
            ExpandableSection(
                title: "การรักษาเร่งด่วน",
                icon: "exclamationmark.triangle.fill",
                items: treatments.immediate,
                isExpanded: expandedSections.contains("immediate")
            ) {
                toggleSection("immediate")
            }
            
            ExpandableSection(
                title: "สารเคมี",
                icon: "flask.fill",
                items: treatments.chemical,
                isExpanded: expandedSections.contains("chemical")
            ) {
                toggleSection("chemical")
            }
            
            ExpandableSection(
                title: "วิธีอินทรีย์",
                icon: "leaf.fill",
                items: treatments.organic,
                isExpanded: expandedSections.contains("organic")
            ) {
                toggleSection("organic")
            }
        }
    }
    
    private func toggleSection(_ section: String) {
        if expandedSections.contains(section) {
            expandedSections.remove(section)
        } else {
            expandedSections.insert(section)
        }
    }
}

struct ExpandableSection: View {
    let title: String
    var icon: String = "chevron.right"
    let items: [String]
    let isExpanded: Bool
    let toggle: () -> Void
    
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Button(action: toggle) {
                HStack {
                    if icon != "chevron.right" {
                        Image(systemName: icon)
                            .foregroundColor(Color(hex: "10B981"))
                    }
                    
                    Text(title)
                        .font(.headline)
                    
                    Spacer()
                    
                    Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }
            .foregroundColor(.primary)
            
            if isExpanded {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(items, id: \.self) { item in
                        HStack(alignment: .top, spacing: 8) {
                            Text("•")
                                .foregroundColor(Color(hex: "10B981"))
                            Text(item)
                                .font(.subheadline)
                        }
                        .foregroundColor(.secondary)
                    }
                }
                .padding()
                .background(Color(UIColor.secondarySystemGroupedBackground))
                .cornerRadius(10)
            }
        }
    }
}

// MARK: - Image Picker
struct ImagePicker: UIViewControllerRepresentable {
    @Binding var image: UIImage?
    @Environment(\.dismiss) var dismiss
    
    func makeUIViewController(context: Context) -> PHPickerViewController {
        var config = PHPickerConfiguration()
        config.filter = .images
        config.selectionLimit = 1
        
        let picker = PHPickerViewController(configuration: config)
        picker.delegate = context.coordinator
        return picker
    }
    
    func updateUIViewController(_ uiViewController: PHPickerViewController, context: Context) {}
    
    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }
    
    class Coordinator: NSObject, PHPickerViewControllerDelegate {
        let parent: ImagePicker
        
        init(_ parent: ImagePicker) {
            self.parent = parent
        }
        
        func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
            parent.dismiss()
            
            guard let provider = results.first?.itemProvider,
                  provider.canLoadObject(ofClass: UIImage.self) else { return }
            
            provider.loadObject(ofClass: UIImage.self) { image, _ in
                DispatchQueue.main.async {
                    self.parent.image = image as? UIImage
                }
            }
        }
    }
}

// MARK: - Camera View
struct CameraView: UIViewControllerRepresentable {
    @Binding var image: UIImage?
    @Environment(\.dismiss) var dismiss
    
    func makeUIViewController(context: Context) -> UIImagePickerController {
        let picker = UIImagePickerController()
        picker.delegate = context.coordinator
        picker.sourceType = .camera
        picker.allowsEditing = true
        return picker
    }
    
    func updateUIViewController(_ uiViewController: UIImagePickerController, context: Context) {}
    
    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }
    
    class Coordinator: NSObject, UIImagePickerControllerDelegate, UINavigationControllerDelegate {
        let parent: CameraView
        
        init(_ parent: CameraView) {
            self.parent = parent
        }
        
        func imagePickerController(_ picker: UIImagePickerController, didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
            if let image = info[.editedImage] as? UIImage ?? info[.originalImage] as? UIImage {
                parent.image = image
            }
            parent.dismiss()
        }
        
        func imagePickerControllerDidCancel(_ picker: UIImagePickerController) {
            parent.dismiss()
        }
    }
}
