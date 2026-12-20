import Flutter
import UIKit
import AVFoundation
import PushKit
import TwilioVoice
import CallKit
import UserNotifications

/// Exposed to Objective-C as `TwilioVoicePlugin`, which is the class name Flutter's generated
/// plugin registrant calls into (`pluginClass` in `pubspec.yaml`).
///
/// This used to be a separate Objective-C shim (`TwilioVoicePlugin.h/.m`) that forwarded to this
/// class. Swift Package Manager does not support mixed-language targets, so the shim was removed
/// and its Objective-C name adopted here instead - keeping the registrant, and any manual
/// `[TwilioVoicePlugin registerWithRegistrar:]` call, working unchanged.
@objc(TwilioVoicePlugin)
public class SwiftTwilioVoicePlugin: NSObject, FlutterPlugin,  FlutterStreamHandler, PKPushRegistryDelegate, NotificationDelegate, CallDelegate, AVAudioPlayerDelegate, CXProviderDelegate {
    let callObserver = CXCallObserver()
    
    final let defaultCallKitIcon = "callkit_icon"
    final let callLoggingEnabledKey = "TV_CALL_LOGGING_ENABLED"
    final let allowIncomingWhileBusyKey = "TV_ALLOW_INCOMING_WHILE_BUSY"
    final let incomingCallDisplayKey = "TV_INCOMING_CALL_DISPLAY"
    /// Incoming call display modes, see `setIncomingCallDisplay`.
    final let incomingCallDisplayModes: Set<String> = ["caller", "callerAndRecipient", "recipient"]
    var callKitIcon: String?

    var _result: FlutterResult?
    private var eventSink: FlutterEventSink?
    
    let kRegistrationTTLInDays = 365
    
    let kCachedDeviceToken = "CachedDeviceToken"
    let kCachedBindingDate = "CachedBindingDate"
    let kClientList = "TwilioContactList"
    private var clients: [String:String]!
    
    var accessToken:String?
    var identity = "alice"
    var callTo: String = "error"
    var defaultCaller = "Unknown Caller"
    var deviceToken: Data? {
        get{UserDefaults.standard.data(forKey: kCachedDeviceToken)}
        set{UserDefaults.standard.setValue(newValue, forKey: kCachedDeviceToken)}
    }
    var callArgs: Dictionary<String, AnyObject> = [String: AnyObject]()
    
    var voipRegistry: PKPushRegistry
    var incomingPushCompletionCallback: (()->Swift.Void?)? = nil
    
    var callInvite:CallInvite?
    var call:Call?

    /// Events raised before the Dart listener attached, held here and flushed in `onListen` rather
    /// than being dropped. Bounded so a long-running app cannot grow this without limit.
    private var pendingEvents: [String] = []
    private let maxPendingEvents = 50

    /// Event prefixes that describe call state, used to tell whether the buffered events already
    /// told Dart about the call in progress.
    private let callStateEventPrefixes = ["Incoming|", "Ringing|", "Answer|", "Connected|"]

    /// Whether this event describes the state of a call, as opposed to a log or status flag.
    private func isCallStateEvent(_ message: String) -> Bool {
        callStateEventPrefixes.contains(where: message.hasPrefix)
    }

    /// Custom parameters of the call in progress.
    private var customParameters: [String: Any]?

    var callKitCompletionCallback: ((Bool)->Swift.Void?)? = nil
    var audioDevice: DefaultAudioDevice = DefaultAudioDevice()
    
    private func hasOtherCalls(besides uuid: UUID) -> Bool {
        let ownUUIDs: [UUID] = [self.call?.uuid, self.callInvite?.uuid].compactMap { $0 }
        return callObserver.calls.contains { c in
            c.uuid != uuid && ownUUIDs.contains(c.uuid)
        }
    }
    
    var callKitProvider: CXProvider
    var callKitCallController: CXCallController
    var userInitiatedDisconnect: Bool = false
    var callOutgoing: Bool = false

    static var appName: String {
        get {
            return (Bundle.main.infoDictionary!["CFBundleName"] as? String) ?? "Define CFBundleName"
        }
    }
    
    public override init() {
        
        //isSpinning = false
        voipRegistry = PKPushRegistry.init(queue: DispatchQueue.main)
        let configuration = CXProviderConfiguration(localizedName: SwiftTwilioVoicePlugin.appName)
        configuration.maximumCallGroups = 1
        configuration.maximumCallsPerCallGroup = 1
        let defaultIcon = UserDefaults.standard.string(forKey: defaultCallKitIcon) ?? defaultCallKitIcon
        let callLoggingEnabled = UserDefaults.standard.optionalBool(forKey: callLoggingEnabledKey) ?? true
        configuration.includesCallsInRecents = callLoggingEnabled
        
        clients = UserDefaults.standard.object(forKey: kClientList)  as? [String:String] ?? [:]
        callKitProvider = CXProvider(configuration: configuration)
        callKitCallController = CXCallController()
        
        //super.init(coder: aDecoder)
        super.init()

        TwilioVoiceSDK.audioDevice = audioDevice
        
        callKitProvider.setDelegate(self, queue: nil)
        _ = updateCallKitIcon(icon: defaultIcon)
        
        voipRegistry.delegate = self
        voipRegistry.desiredPushTypes = Set([PKPushType.voIP])
    }
    
    
    deinit {
        // CallKit has an odd API contract where the developer must call invalidate or the CXProvider is leaked.
        callKitProvider.invalidate()
    }
    
    
    public static func register(with registrar: FlutterPluginRegistrar) {
        
        let instance = SwiftTwilioVoicePlugin()
        let methodChannel = FlutterMethodChannel(name: "twilio_voice/messages", binaryMessenger: registrar.messenger())
        let eventChannel = FlutterEventChannel(name: "twilio_voice/events", binaryMessenger: registrar.messenger())
        eventChannel.setStreamHandler(instance)
        registrar.addMethodCallDelegate(instance, channel: methodChannel)
        registrar.addApplicationDelegate(instance)
    }
    
    public func handle(_ flutterCall: FlutterMethodCall, result: @escaping FlutterResult) {
        _result = result
        
        let arguments: Dictionary<String, AnyObject> = flutterCall.arguments as? Dictionary<String, AnyObject> ?? [:]
        
        if flutterCall.method == "tokens" {
            guard let token = arguments["accessToken"] as? String else {
                result(FlutterError(code: "INVALID_ARGUMENTS", message: "Missing accessToken", details: nil))
                return
            }
            self.accessToken = token;
            guard let deviceToken = deviceToken else {
                self.sendPhoneCallEvents(description: "LOG|Device token is nil. Cannot register for VoIP push notifications.", isError: false)
                return
            }
            if let token = accessToken {
                self.sendPhoneCallEvents(description: "LOG|pushRegistry:attempting to register with twilio", isError: false)
                TwilioVoiceSDK.register(accessToken: token, deviceToken: deviceToken) { (error) in
                    if let error = error {
                        self.sendPhoneCallEvents(description: "LOG|An error occurred while registering: \(error.localizedDescription)", isError: false)
                    }
                    else {
                        self.sendPhoneCallEvents(description: "LOG|Successfully registered for VoIP push notifications.", isError: false)
                    }
                }
            }
        } else if flutterCall.method == "makeCall" {
            // makeCall requires To/From; fail the call rather than silently returning,
            // which would leave the awaiting Dart Future hanging forever.
            guard let callTo = arguments["To"] as? String else {
                result(FlutterError(code: "MALFORMED_ARGUMENTS", message: "No 'To' argument provided or invalid type", details: nil))
                return
            }
            guard let callFrom = arguments["From"] as? String else {
                result(FlutterError(code: "MALFORMED_ARGUMENTS", message: "No 'From' argument provided or invalid type", details: nil))
                return
            }
            self.callArgs = arguments
            self.callOutgoing = true
            if let accessToken = arguments["accessToken"] as? String{
                self.accessToken = accessToken
            }
            self.callTo = callTo
            self.identity = callFrom
            makeCall(to: callTo)
        } else if flutterCall.method == "connect" {
            // Raw connect: To/From are optional (routing decided by the TwiML app). The
            // double-optional cast only fails when a value is present with a wrong type.
            guard let callTo = arguments["To"] as? String? else {
                result(FlutterError(code: "MALFORMED_ARGUMENTS", message: "'To' argument has invalid type", details: nil))
                return
            }
            guard let callFrom = arguments["From"] as? String? else {
                result(FlutterError(code: "MALFORMED_ARGUMENTS", message: "'From' argument has invalid type", details: nil))
                return
            }
            self.callArgs = arguments
            self.callOutgoing = true
            if let accessToken = arguments["accessToken"] as? String{
                self.accessToken = accessToken
            }
            self.callTo = callTo ?? ""
            self.identity = callFrom ?? ""
            makeCall(to: self.callTo)
        }
        else if flutterCall.method == "toggleMute"
        {
            guard let muted = arguments["muted"] as? Bool else {
                result(FlutterError(code: "MALFORMED_ARGUMENTS", message: "No 'muted' argument provided or invalid type", details: nil))
                return
            }
            guard let call = self.call, let uuid = call.uuid else {
                result(FlutterError(code: "MUTE_ERROR", message: "No call to be muted", details: nil))
                return
            }
            // Route through CallKit so the system call UI stays in sync. The
            // CXSetMutedCallAction handler applies the state to the Twilio call and
            // emits the Mute/Unmute event.
            let muteAction = CXSetMutedCallAction(call: uuid, muted: muted)
            callKitCallController.request(CXTransaction(action: muteAction)) { error in
                DispatchQueue.main.async {
                    if let error = error {
                        self.sendPhoneCallEvents(description: "LOG|Failed to set mute state: \(error.localizedDescription)", isError: false)
                        result(FlutterError(code: "MUTE_ERROR", message: error.localizedDescription, details: nil))
                    } else {
                        result(true)
                    }
                }
            }
        }
        else if flutterCall.method == "isMuted"
        {
            if(self.call != nil) {
                result(self.call!.isMuted);
            } else {
                result(false);
            }
        }
        else if flutterCall.method == "toggleSpeaker"
        {
            guard let speakerIsOn = arguments["speakerIsOn"] as? Bool else {return}
            toggleAudioRoute(toSpeaker: speakerIsOn)
            guard let eventSink = eventSink else {
                return
            }
            eventSink(speakerIsOn ? "Speaker On" : "Speaker Off")
        }
        else if flutterCall.method == "isOnSpeaker"
        {
            let isOnSpeaker: Bool = isSpeakerOn();
            result(isOnSpeaker);
        }
        else if flutterCall.method == "toggleBluetooth"
        {
            guard let bluetoothOn = arguments["bluetoothOn"] as? Bool else {return}
            // TODO: toggle bluetooth
            // toggleAudioRoute(toSpeaker: speakerIsOn)
            guard let eventSink = eventSink else {
                return
            }
            eventSink(bluetoothOn ? "Bluetooth On" : "Bluetooth Off")
        }
        else if flutterCall.method == "isBluetoothOn"
        {
            let isBluetoothOn: Bool = isBluetoothOn();
            result(isBluetoothOn);
        }
        else if flutterCall.method == "call-sid"
        {
            result(self.call == nil ? nil : self.call!.sid);
            return;
        }
        else if flutterCall.method == "isOnCall"
        {
            result(self.call != nil);
            return;
        }
        else if flutterCall.method == "sendDigits"
        {
            guard let digits = arguments["digits"] as? String else {return}
            if (self.call != nil) {
                self.call!.sendDigits(digits);
            }
        }
        /* else if flutterCall.method == "receiveCalls"
         {
         guard let clientIdentity = arguments["clientIdentifier"] as? String else {return}
         self.identity = clientIdentity;
         } */
        else if flutterCall.method == "holdCall" {
            guard let shouldHold = arguments["shouldHold"] as? Bool else {
                result(FlutterError(code: "MALFORMED_ARGUMENTS", message: "No 'shouldHold' argument provided or invalid type", details: nil))
                return
            }
            guard let call = self.call, let uuid = call.uuid else {
                result(false)
                return
            }
            if (call.isOnHold == shouldHold) {
                result(true)
                return
            }
            // Route through CallKit so the system call UI stays in sync. The
            // CXSetHeldCallAction handler applies the state to the Twilio call and
            // emits the Hold/Unhold event.
            let holdAction = CXSetHeldCallAction(call: uuid, onHold: shouldHold)
            callKitCallController.request(CXTransaction(action: holdAction)) { error in
                DispatchQueue.main.async {
                    if let error = error {
                        self.sendPhoneCallEvents(description: "LOG|Failed to set hold state: \(error.localizedDescription)", isError: false)
                        result(false)
                    } else {
                        result(true)
                    }
                }
            }
        }
        else if flutterCall.method == "isHolding" {
            if(self.call != nil) {
                result(self.call!.isOnHold);
            } else {
                result(false);
            }
        }
        else if flutterCall.method == "answer" {
            if(self.callInvite != nil) {
                let ci = self.callInvite!
                self.sendPhoneCallEvents(description: "LOG|answer method invoked", isError: false)
                self.answerCall(callInvite: ci)
            } else {
                let ferror: FlutterError = FlutterError(code: "ANSWER_ERROR", message: "No call invite to answer", details: nil)
                _result!(ferror)
            }
        }
        else if flutterCall.method == "unregister" {
            guard let deviceToken = deviceToken else {
                return
            }
            if let token = arguments["accessToken"] as? String{
                self.unregisterTokens(token: token, deviceToken: deviceToken)
            }else if let token = accessToken{
                self.unregisterTokens(token: token, deviceToken: deviceToken)
            }
            
        }else if flutterCall.method == "hangUp"{
            // Hang up on-going/active call
            if let uuid = self.call?.uuid {
                self.sendPhoneCallEvents(description: "LOG|hangUp method invoked", isError: false)
                self.userInitiatedDisconnect = true
                performEndCallAction(uuid: uuid)
                //self.toggleUIState(isEnabled: false, showCallControl: false)
            } else if let invite = self.callInvite {
                performEndCallAction(uuid: invite.uuid)
            }
        }else if flutterCall.method == "registerClient"{
            guard let clientId = arguments["id"] as? String, let clientName =  arguments["name"] as? String else {return}
            if clients[clientId] == nil || clients[clientId] != clientName{
                clients[clientId] = clientName
                UserDefaults.standard.set(clients, forKey: kClientList)
            }
            
        }else if flutterCall.method == "unregisterClient"{
            guard let clientId = arguments["id"] as? String else {return}
            clients.removeValue(forKey: clientId)
            UserDefaults.standard.set(clients, forKey: kClientList)
            
        }else if flutterCall.method == "defaultCaller"{
            guard let caller = arguments["defaultCaller"] as? String else {return}
            defaultCaller = caller
            if(clients["defaultCaller"] == nil || clients["defaultCaller"] != defaultCaller){
                clients["defaultCaller"] = defaultCaller
                UserDefaults.standard.set(clients, forKey: kClientList)
            }
        }else if flutterCall.method == "hasMicPermission" {
            let permission = AVAudioSession.sharedInstance().recordPermission
            result(permission == .granted)
            return
        }else if flutterCall.method == "requestMicPermission"{
            switch(AVAudioSession.sharedInstance().recordPermission){
            case .granted:
                result(true)
            case .denied:
                result(false)
            case .undetermined:
                AVAudioSession.sharedInstance().requestRecordPermission({ (granted) in
                    result(granted)
                })
            @unknown default:
                result(false)
            }
            return
        } else if flutterCall.method == "hasBluetoothPermission" {
            result(true)
            return
        }else if flutterCall.method == "requestBluetoothPermission"{
            result(true)
            return
        } else if flutterCall.method == "showNotifications" {
            guard let show = arguments["show"] as? Bool else{return}
            let prefsShow = UserDefaults.standard.optionalBool(forKey: "show-notifications") ?? true
            if show != prefsShow{
                UserDefaults.standard.setValue(show, forKey: "show-notifications")
            }
            result(true)
            return
        } else if flutterCall.method == "updateCallKitIcon" {
            let newIcon = arguments["icon"] as? String ?? defaultCallKitIcon
            
            // update icon & persist
            result(updateCallKitIcon(icon: newIcon))
            return
        } else if flutterCall.method == "setAllowIncomingWhileBusy" {
            guard let allow = arguments["allow"] as? Bool else {
                result(FlutterError(code: "MALFORMED_ARGUMENTS", message: "No 'allow' argument provided or invalid type", details: nil))
                return
            }
            UserDefaults.standard.set(allow, forKey: allowIncomingWhileBusyKey)
            result(true)
        } else if flutterCall.method == "setIncomingCallDisplay" {
            guard let display = arguments["display"] as? String, incomingCallDisplayModes.contains(display) else {
                result(FlutterError(code: "MALFORMED_ARGUMENTS", message: "No valid 'display' argument provided", details: nil))
                return
            }
            UserDefaults.standard.set(display, forKey: incomingCallDisplayKey)
            result(true)
            return
        } else if flutterCall.method == "getIncomingCallDisplay" {
            result(UserDefaults.standard.string(forKey: incomingCallDisplayKey) ?? "caller")
            return
        } else if flutterCall.method == "getAllowIncomingWhileBusy" {
            // Mirror the default used by callInviteReceived when the key was never set.
            result(UserDefaults.standard.optionalBool(forKey: allowIncomingWhileBusyKey) ?? true)
        } else if flutterCall.method == "enableCallLogging" {
            let value = arguments["enable"] as? Bool ?? true
            
            result(updateEnableCallLogging(value))
            return
        }
        result(true)
    }
    
    /// Set and persist call logging in app preferences
    /// - Parameter value: value, true if it should be enabled
    func updateEnableCallLogging(_ value: Bool) -> Bool {
        // Updating callkit configuration
        let configuration = callKitProvider.configuration
        configuration.includesCallsInRecents = value
        callKitProvider.configuration = configuration

        // Save and persist setting
        UserDefaults.standard.set(value, forKey: callLoggingEnabledKey)
        return true;
    }
    
    /// Updates the CallkitProvider configuration with a new icon, and saves this change to future use.
    /// - Parameter icon: icon path / name
    /// - Returns: true if succesful
    func updateCallKitIcon(icon: String) -> Bool {
        if let newIcon = UIImage(named: icon) {
            let configuration = callKitProvider.configuration;
            
            // set new callkit icon
            configuration.iconTemplateImageData = newIcon.pngData()
            callKitProvider.configuration = configuration
         
            // save new icon to persist across sessions
            UserDefaults.standard.set(icon, forKey: defaultCallKitIcon)
            
            return true;
        }
        
        return false;
    }

    func answerCall(callInvite: CallInvite) {
        let answerCallAction = CXAnswerCallAction(call: callInvite.uuid)
        let transaction = CXTransaction(action: answerCallAction)
        
        callKitCallController.request(transaction)  { error in
            if let error = error {
                self.sendPhoneCallEvents(description: "LOG|AnswerCallAction transaction request failed: \(error.localizedDescription)", isError: false)
                return
            }
        }
    }
    
    func makeCall(to: String)
    {
        // Cancel the previous call before making another one.
        if (self.call != nil) {
            self.userInitiatedDisconnect = true
            if let uuid = self.call?.uuid {
                performEndCallAction(uuid: uuid)
            }
        } else {
            let uuid = UUID()
            
            self.checkRecordPermission { (permissionGranted) in
                if (!permissionGranted) {
                    let alertController: UIAlertController = UIAlertController(title: String(format:  NSLocalizedString("mic_permission_title", comment: "") , SwiftTwilioVoicePlugin.appName),
                                                                               message: NSLocalizedString( "mic_permission_subtitle", comment: ""),
                                                                               preferredStyle: .alert)
                    
                    let continueWithMic: UIAlertAction = UIAlertAction(title: NSLocalizedString("btn_continue_no_mic", comment: ""),
                                                                       style: .default,
                                                                       handler: { (action) in
                                                                        self.performStartCallAction(uuid: uuid, handle: to)
                                                                       })
                    alertController.addAction(continueWithMic)
                    
                    let goToSettings: UIAlertAction = UIAlertAction(title:NSLocalizedString("btn_settings", comment: ""),
                                                                    style: .default,
                                                                    handler: { (action) in
                                                                        UIApplication.shared.open(URL(string: UIApplication.openSettingsURLString)!,
                                                                                                  options: [UIApplication.OpenExternalURLOptionsKey.universalLinksOnly: false],
                                                                                                  completionHandler: nil)
                                                                    })
                    alertController.addAction(goToSettings)
                    
                    let cancel: UIAlertAction = UIAlertAction(title: NSLocalizedString("btn_cancel", comment: ""),
                                                              style: .cancel,
                                                              handler: { (action) in
                                                                //self.toggleUIState(isEnabled: true, showCallControl: false)
                                                                //self.stopSpin()
                                                              })
                    alertController.addAction(cancel)
                    guard let currentViewController = UIApplication.shared.keyWindow?.topMostViewController() else {
                        return
                    }
                    currentViewController.present(alertController, animated: true, completion: nil)
                    
                } else {
                    self.performStartCallAction(uuid: uuid, handle: to)
                }
            }
        }
    }
    
    func checkRecordPermission(completion: @escaping (_ permissionGranted: Bool) -> Void) {
        switch AVAudioSession.sharedInstance().recordPermission {
        case .granted:
            // Record permission already granted.
            completion(true)
            break
        case .denied:
            // Record permission denied.
            completion(false)
            break
        case .undetermined:
            // Requesting record permission.
            // Optional: pop up app dialog to let the users know if they want to request.
            AVAudioSession.sharedInstance().requestRecordPermission({ (granted) in
                completion(granted)
            })
            break
        default:
            completion(false)
            break
        }
    }
    
    
    // MARK: PKPushRegistryDelegate
    public func pushRegistry(_ registry: PKPushRegistry, didUpdate credentials: PKPushCredentials, for type: PKPushType) {
        self.sendPhoneCallEvents(description: "LOG|pushRegistry:didUpdatePushCredentials:forType:", isError: false)
        
        if (type != .voIP) {
            return
        }
        
        guard registrationRequired() || deviceToken != credentials.token else {
            self.sendPhoneCallEvents(description: "LOG|pushRegistry:didUpdatePushCredentials device token unchanged, no update needed.", isError: false)
            return
        }

        self.sendPhoneCallEvents(description: "LOG|pushRegistry:didUpdatePushCredentials:forType: device token updated", isError: false)
        let deviceToken = credentials.token
        
        self.sendPhoneCallEvents(description: "LOG|pushRegistry:attempting to register with twilio", isError: false)
        if let token = accessToken {
            TwilioVoiceSDK.register(accessToken: token, deviceToken: deviceToken) { (error) in
                if let error = error {
                    self.sendPhoneCallEvents(description: "LOG|An error occurred while registering: \(error.localizedDescription)", isError: false)
                }
                else {
                    self.sendPhoneCallEvents(description: "LOG|Successfully registered for VoIP push notifications.", isError: false)
                }
            }
        }
        self.deviceToken = deviceToken
        UserDefaults.standard.set(Date(), forKey: kCachedBindingDate)

        self.sendPhoneCallEvents(description: "DEVICETOKEN|\(hexString(deviceToken))", isError: false)
    }
    
    /**
      * The TTL of a registration is 1 year. The TTL for registration for this device/identity pair is reset to
      * 1 year whenever a new registration occurs or a push notification is sent to this device/identity pair.
      * This method checks if binding exists in UserDefaults, and if half of TTL has been passed then the method
      * will return true, else false.
      */
     func registrationRequired() -> Bool {
         guard let lastBindingCreated = UserDefaults.standard.object(forKey: kCachedBindingDate) as? Date else {
             self.sendPhoneCallEvents(description: "LOG|Registration required: true, last binding date not found", isError: false)
             return true
         }

         let date = Date()
         var components = DateComponents()
         components.setValue(kRegistrationTTLInDays/2, for: .day)
         guard let expirationDate = Calendar.current.date(byAdding: components, to: lastBindingCreated) else {
             return true
         }

         if expirationDate.compare(date) == ComparisonResult.orderedDescending {
             self.sendPhoneCallEvents(description: "LOG|Registration required: false, half of TTL not passed", isError: false)
             return false
         }
         return true;
     }
    
    /// Formats an APNs push token as a hex string for the DEVICETOKEN| event. The raw token
    /// is opaque binary: decoding it as UTF-8 yields replacement characters, and a 0x7C byte
    /// would collide with the '|' event separator.
    private func hexString(_ data: Data) -> String {
        return data.map { String(format: "%02x", $0) }.joined()
    }

    public func pushRegistry(_ registry: PKPushRegistry, didInvalidatePushTokenFor type: PKPushType) {
        self.sendPhoneCallEvents(description: "LOG|pushRegistry:didInvalidatePushTokenForType:", isError: false)

        if (type != .voIP) {
            return
        }

        self.unregister()

        // The push token is no longer valid: drop the cached token and binding date so a
        // later `tokens` call cannot re-register the dead token with Twilio. (unregister()
        // above reads the cached token synchronously before this runs.) A fresh token
        // arrives via pushRegistry(didUpdate:) when PushKit issues new credentials.
        UserDefaults.standard.removeObject(forKey: kCachedDeviceToken)
        UserDefaults.standard.removeObject(forKey: kCachedBindingDate)
    }
    
    func unregister() {
        
        guard let deviceToken = deviceToken, let token = accessToken else {
            self.sendPhoneCallEvents(description: "LOG|Missing required parameters to unregister", isError: false)
            return
        }
        
        self.unregisterTokens(token: token, deviceToken: deviceToken)
    }
    
    func unregisterTokens(token: String, deviceToken: Data) {
        TwilioVoiceSDK.unregister(accessToken: token, deviceToken: deviceToken) { (error) in
            if let error = error {
                self.sendPhoneCallEvents(description: "LOG|An error occurred while unregistering: \(error.localizedDescription)", isError: false)
            } else {
                self.sendPhoneCallEvents(description: "LOG|Successfully unregistered from VoIP push notifications.", isError: false)
            }
        }
        //UserDefaults.standard.removeObject(forKey: kCachedDeviceToken)
        
        // Remove the cached binding as credentials are invalidated
        //UserDefaults.standard.removeObject(forKey: kCachedBindingDate)
    }
    
    /**
     * Try using the `pushRegistry:didReceiveIncomingPushWithPayload:forType:withCompletionHandler:` method if
     * your application is targeting iOS 11. According to the docs, this delegate method is deprecated by Apple.
     */
    public func pushRegistry(_ registry: PKPushRegistry, didReceiveIncomingPushWith payload: PKPushPayload, for type: PKPushType) {
        self.sendPhoneCallEvents(description: "LOG|pushRegistry:didReceiveIncomingPushWithPayload:forType:", isError: false)

        if (type == PKPushType.voIP) {
            if !TwilioVoiceSDK.handleNotification(payload.dictionaryPayload, delegate: self, delegateQueue: nil) {
                self.sendPhoneCallEvents(description: "LOG|Unhandled VoIP push: not a valid Twilio Voice notification", isError: false)
            }
        }
    }
    
    /**
     * This delegate method is available on iOS 11 and above. Call the completion handler once the
     * notification payload is passed to the `TwilioVoice.handleNotification()` method.
     */
    public func pushRegistry(_ registry: PKPushRegistry, didReceiveIncomingPushWith payload: PKPushPayload, for type: PKPushType, completion: @escaping () -> Void) {
        self.sendPhoneCallEvents(description: "LOG|pushRegistry:didReceiveIncomingPushWithPayload:forType:completion:", isError: false)
        // Save for later when the notification is properly handled.
//        self.incomingPushCompletionCallback = completion

        let osVersion = ProcessInfo.processInfo.operatingSystemVersion

        if (type == PKPushType.voIP) {
            if !TwilioVoiceSDK.handleNotification(payload.dictionaryPayload, delegate: self, delegateQueue: nil) {
                self.sendPhoneCallEvents(description: "LOG|Unhandled VoIP push: not a valid Twilio Voice notification", isError: false)
                // iOS 13+ PushKit contract: every VoIP push MUST report an incoming call to
                // CallKit before completion() runs, or the system terminates the app (and can
                // stop delivering VoIP pushes). This push is not a valid Twilio invite - so a
                // real call is never reported - so report a placeholder call and immediately end
                // it to satisfy the contract.
                if osVersion.majorVersion >= 13 {
                    self.reportFailedIncomingCall()
                }
            }
        }

        if osVersion.majorVersion < 13 {
            // Save for later when the notification is properly handled.
            self.incomingPushCompletionCallback = completion
        } else {
            /**
             * The Voice SDK processes the call notification and returns the call invite synchronously. Report the incoming call to
             * CallKit and fulfill the completion before exiting this callback method.
             */
            completion()
        }
    }

    // MARK: CallKit call queries
    func isCallActive(uuid: UUID) -> Bool {
        return callObserver.calls.contains { $0.uuid == uuid && !$0.hasEnded }
    }
    
    func incomingPushHandled() {
        if let completion = self.incomingPushCompletionCallback {
            self.incomingPushCompletionCallback = nil
            completion()
        }
    }
    
    // MARK: TVONotificaitonDelegate
    public func callInviteReceived(callInvite: CallInvite) {
        self.sendPhoneCallEvents(description: "LOG|callInviteReceived:", isError: false)
        
        /**
         * The TTL of a registration is 1 year. The TTL for registration for this device/identity
         * pair is reset to 1 year whenever a new registration occurs or a push notification is
         * sent to this device/identity pair.
         */
        UserDefaults.standard.set(Date(), forKey: kCachedBindingDate)
        
        // Reported to Dart exactly as Twilio sent it, `client:` prefix included - the events carry
        // the handle, not a display name. Resolving one is reportIncomingCall's job.
        let from: String = callInvite.from ?? ""

        // Check if the user has allowed incoming calls while busy. If not, reject the call invite if there is an active call or call invite.
        // Ensure we report a failed call to CallKit.
        let allowIncomingWhileBusy = UserDefaults.standard.optionalBool(forKey: allowIncomingWhileBusyKey) ?? true
        if !allowIncomingWhileBusy && (self.call != nil || self.callInvite != nil) {
            self.sendPhoneCallEvents(description: "LOG|callInviteReceived: already on a call and allowIncomingWhileBusy is false, rejecting", isError: false)
            reportFailedIncomingCall()
            callInvite.reject()
            return
        }

        self.sendPhoneCallEvents(description: "Incoming|\(from)|\(callInvite.to)|Incoming\(formatCustomParams(params: callInvite.customParameters))", isError: false)
        self.sendPhoneCallEvents(description: "Ringing|\(from)|\(callInvite.to)|Incoming\(formatCustomParams(params: callInvite.customParameters))", isError: false)
        reportIncomingCall(from: callInvite.from ?? "", to: callInvite.to, uuid: callInvite.uuid, params: callInvite.customParameters)
        self.callInvite = callInvite
        self.customParameters = callInvite.customParameters
    }
    
    func formatCustomParams(params: [String:Any]?)->String{
        guard let map = params else{return ""}
        do{
            let jsonData = try JSONSerialization.data(withJSONObject: map)
            if let jsonStr = String(data: jsonData, encoding: .utf8){
                return "|\(jsonStr )"
            }
        }catch{
            print("unable to send custom parameters")
        }
        return ""
    }
    
    public func cancelledCallInviteReceived(cancelledCallInvite: CancelledCallInvite, error: Error) {
        self.sendPhoneCallEvents(description: "Missed Call", isError: false)
        self.sendPhoneCallEvents(description: "LOG|cancelledCallInviteCanceled:", isError: false)
        self.showMissedCallNotification(from: cancelledCallInvite.from, to: cancelledCallInvite.to)
        if (self.callInvite == nil) {
            self.sendPhoneCallEvents(description: "LOG|No pending call invite", isError: false)
            return
        }
        
        if let ci = self.callInvite {
            performEndCallAction(uuid: ci.uuid)
        }
    }
    
    func showMissedCallNotification(from:String?, to:String?){
        guard UserDefaults.standard.optionalBool(forKey: "show-notifications") ?? true else{return}
        let notificationCenter = UNUserNotificationCenter.current()

       
        notificationCenter.getNotificationSettings { (settings) in
          if settings.authorizationStatus == .authorized {
            let content = UNMutableNotificationContent()
            var userName:String?
            if var from = from{
                if(from.contains("client:")) {
                    from = from.replacingOccurrences(of: "client:", with: "")
                    userName = self.clients[from];
                } else {
                    userName = from
                }
                content.userInfo = ["type":"twilio-missed-call", "From":from]
                if let to = to{
                    content.userInfo["To"] = to
                }
            }

            let title = userName ?? self.clients["defaultCaller"] ?? self.defaultCaller
            content.title = title
            content.body = NSLocalizedString("notification_missed_call_body", comment: "")

            let trigger = UNTimeIntervalNotificationTrigger(timeInterval: 1, repeats: false)
            let request = UNNotificationRequest(identifier: UUID().uuidString,
                                                content: content,
                                                trigger: trigger)

                notificationCenter.add(request) { (error) in
                    if let error = error {
                        print("Notification Error: ", error)
                    }
                }

          }
        }
    }

    // MARK: TVOCallDelegate
    public func callDidStartRinging(call: Call) {
        let direction = (self.callOutgoing ? "Outgoing" : "Incoming")
        // Raw handles: substituting our own identity/dialled number would report values Twilio
        // never sent, which Android and web do not do.
        let from = call.from ?? ""
        let to = call.to ?? ""
        self.sendPhoneCallEvents(description: "Ringing|\(from)|\(to)|\(direction)", isError: false)

        //self.placeCallButton.setTitle("Ringing", for: .normal)
    }

    public func callDidConnect(call: Call) {
        let direction = (self.callOutgoing ? "Outgoing" : "Incoming")
        let from = call.from ?? ""
        let to = call.to ?? ""
        self.sendPhoneCallEvents(description: "Connected|\(from)|\(to)|\(direction)", isError: false)

        if let callKitCompletionCallback = callKitCompletionCallback {
            callKitCompletionCallback(true)
        }

        toggleAudioRoute(toSpeaker: false)
    }

    public func call(call: Call, isReconnectingWithError error: Error) {
        self.sendPhoneCallEvents(description: "Reconnecting", isError: false)

    }

    public func callDidReconnect(call: Call) {
        self.sendPhoneCallEvents(description: "Reconnected", isError: false)
    }

    /// Source: https://twilio.github.io/twilio-voice-ios/docs/latest/Protocols/TVOCallDelegate.html#//api/name/call:didReceiveQualityWarnings:previousWarnings:
    public func callDidReceiveQualityWarnings(call: Call, currentWarnings: Set<NSNumber>, previousWarnings: Set<NSNumber>) {
        let current = wireNames(for: currentWarnings)
        let previous = wireNames(for: previousWarnings)
        self.sendPhoneCallEvents(description: "Quality|\(current)|\(previous)", isError: false)
    }

    /// Source: https://twilio.github.io/twilio-voice-ios/docs/latest/Constants/TVOCallQualityWarning.html
    private func wireNames(for warnings: Set<NSNumber>) -> String {
        return warnings.compactMap { warning -> String? in
            guard let value = Call.QualityWarning(rawValue: warning.uintValue) else { return nil }
            switch value {
            case .highRtt: return "high-rtt"
            case .highJitter: return "high-jitter"
            case .highPacketsLostFraction: return "high-packet-loss"
            case .lowMos: return "low-mos"
            case .constantAudioInputLevel: return "constant-audio-input-level"
            @unknown default: return nil
            }
        }.joined(separator: ",")
    }

    public func callDidFailToConnect(call: Call, error: Error) {
        self.sendPhoneCallEvents(description: "LOG|Call failed to connect: \(error.localizedDescription)", isError: false)
        self.sendPhoneCallEvents(description: "Call Ended", isError: false)
        if(error.localizedDescription.contains("Access Token expired")){
            if let deviceToken = deviceToken {
                self.sendPhoneCallEvents(description: "DEVICETOKEN|\(hexString(deviceToken))", isError: false)
            }
        }
        if let completion = self.callKitCompletionCallback {
            completion(false)
        }


        if let uuid = call.uuid {
            callKitProvider.reportCall(with: uuid, endedAt: Date(), reason: CXCallEndedReason.failed)
        }
        callDisconnected()
    }

    public func callDidDisconnect(call: Call, error: Error?) {
        self.sendPhoneCallEvents(description: "Call Ended", isError: false)
        if let error = error {
            self.sendPhoneCallEvents(description: "LOG|Call Failed: \(error.localizedDescription)", isError: false)
        }

        if !self.userInitiatedDisconnect {
            var reason = CXCallEndedReason.remoteEnded
            self.sendPhoneCallEvents(description: "LOG|User initiated disconnect", isError: false)
            if error != nil {
                reason = .failed
            }

            if let uuid = call.uuid {
                self.callKitProvider.reportCall(with: uuid, endedAt: Date(), reason: reason)
            }
        }

        callDisconnected()
    }

    func callDisconnected() {
        self.sendPhoneCallEvents(description: "LOG|Call Disconnected", isError: false)
        if (self.call != nil) {

            self.sendPhoneCallEvents(description: "LOG|Setting call to nil", isError: false)
            self.call = nil
        }
        if (self.callInvite != nil) {
            self.callInvite = nil
        }
        self.customParameters = nil
        self.callArgs = [String: AnyObject]()

        self.callOutgoing = false
        self.userInitiatedDisconnect = false

    }

    func isSpeakerOn() -> Bool {
        // Source: https://stackoverflow.com/a/51759708/4628115
        let currentRoute = AVAudioSession.sharedInstance().currentRoute
        for output in currentRoute.outputs {
            switch output.portType {
                case AVAudioSession.Port.builtInSpeaker:
                    return true;
                default:
                    return false;
            }
        }
        return false;
    }

    // TODO
    func isBluetoothOn() -> Bool {
        return false;
    }

    // MARK: AVAudioSession
    func toggleAudioRoute(toSpeaker: Bool) {
        // The mode set by the Voice SDK is "VoiceChat" so the default audio route is the built-in receiver. Use port override to switch the route.
        audioDevice.block = {
            DefaultAudioDevice.DefaultAVAudioSessionConfigurationBlock()
            do {
                if (toSpeaker) {
                    try AVAudioSession.sharedInstance().overrideOutputAudioPort(.speaker)
                } else {
                    try AVAudioSession.sharedInstance().overrideOutputAudioPort(.none)
                }
            } catch {
                self.sendPhoneCallEvents(description: "LOG|\(error.localizedDescription)", isError: false)
            }
        }
        audioDevice.block()
    }

    // MARK: CXProviderDelegate
    public func providerDidReset(_ provider: CXProvider) {
        self.sendPhoneCallEvents(description: "LOG|providerDidReset:", isError: false)
        audioDevice.isEnabled = false
    }

    public func providerDidBegin(_ provider: CXProvider) {
        self.sendPhoneCallEvents(description: "LOG|providerDidBegin", isError: false)
    }

    public func provider(_ provider: CXProvider, didActivate audioSession: AVAudioSession) {
        self.sendPhoneCallEvents(description: "LOG|provider:didActivateAudioSession:", isError: false)
        audioDevice.isEnabled = true
    }

    public func provider(_ provider: CXProvider, didDeactivate audioSession: AVAudioSession) {
        self.sendPhoneCallEvents(description: "LOG|provider:didDeactivateAudioSession:", isError: false)
        audioDevice.isEnabled = false
    }

    public func provider(_ provider: CXProvider, timedOutPerforming action: CXAction) {
        self.sendPhoneCallEvents(description: "LOG|provider:timedOutPerformingAction:", isError: false)
    }

    public func provider(_ provider: CXProvider, perform action: CXStartCallAction) {
        self.sendPhoneCallEvents(description: "LOG|provider:performStartCallAction:", isError: false)

        // in the event of device disabled from previous call ending while new call is connecting, we check
        // CXCallObserver for any new/active calls besides our current call to set audio device enabled state
        audioDevice.isEnabled = hasOtherCalls(besides: action.callUUID)

        provider.reportOutgoingCall(with: action.callUUID, startedConnectingAt: Date())

        self.performVoiceCall(uuid: action.callUUID, client: "") { (success) in
            if (success) {
                self.sendPhoneCallEvents(description: "LOG|provider:performVoiceCall() successful", isError: false)
                provider.reportOutgoingCall(with: action.callUUID, connectedAt: Date())
            } else {
                self.sendPhoneCallEvents(description: "LOG|provider:performVoiceCall() failed", isError: false)
                provider.reportCall(with: action.callUUID, endedAt: Date(), reason: .failed)
            }
        }
        action.fulfill()
    }

    public func provider(_ provider: CXProvider, perform action: CXAnswerCallAction) {
        self.sendPhoneCallEvents(description: "LOG|provider:performAnswerCallAction:", isError: false)

        // AudioDevice may be active, but has not yet started for this call i.e. we keep previous state.
        audioDevice.isEnabled = hasOtherCalls(besides: action.callUUID)

        self.performAnswerVoiceCall(uuid: action.callUUID) { (success) in
            if success {
                self.sendPhoneCallEvents(description: "LOG|provider:performAnswerVoiceCall() successful", isError: false)
            } else {
                self.sendPhoneCallEvents(description: "LOG|provider:performAnswerVoiceCall() failed:", isError: false)
                provider.reportCall(with: action.callUUID, endedAt: Date(), reason: .failed)
            }
        }

        action.fulfill()
    }

    public func provider(_ provider: CXProvider, perform action: CXEndCallAction) {
        self.sendPhoneCallEvents(description: "LOG|provider:performEndCallAction:", isError: false)


        if (self.callInvite != nil) {
            self.sendPhoneCallEvents(description: "LOG|provider:performEndCallAction: rejecting call", isError: false)
            self.callInvite?.reject()
            self.callInvite = nil
            self.customParameters = nil
        }else if let call = self.call {
            self.sendPhoneCallEvents(description: "LOG|provider:performEndCallAction: disconnecting call", isError: false)
            call.disconnect()
        }
        action.fulfill()
    }

    public func provider(_ provider: CXProvider, perform action: CXSetHeldCallAction) {
        self.sendPhoneCallEvents(description: "LOG|provider:performSetHeldAction:", isError: false)
        if let call = self.call {
            call.isOnHold = action.isOnHold
            self.sendPhoneCallEvents(description: action.isOnHold ? "Hold" : "Unhold", isError: false)
            action.fulfill()
        } else {
            action.fail()
        }
    }

    public func provider(_ provider: CXProvider, perform action: CXSetMutedCallAction) {
        self.sendPhoneCallEvents(description: "LOG|provider:performSetMutedAction:", isError: false)

        if let call = self.call {
            call.isMuted = action.isMuted
            self.sendPhoneCallEvents(description: action.isMuted ? "Mute" : "Unmute", isError: false)
            action.fulfill()
        } else {
            action.fail()
        }
    }

    // MARK: Call Kit Actions
    func performStartCallAction(uuid: UUID, handle: String) {
        let callHandle = CXHandle(type: .generic, value: handle)
        let startCallAction = CXStartCallAction(call: uuid, handle: callHandle)
        let transaction = CXTransaction(action: startCallAction)

        callKitCallController.request(transaction)  { error in
            if let error = error {
                self.sendPhoneCallEvents(description: "LOG|StartCallAction transaction request failed: \(error.localizedDescription)", isError: false)
                return
            }

            self.sendPhoneCallEvents(description: "LOG|StartCallAction transaction request successful", isError: false)
            
            var callerName: String?
            if(handle.contains("client:")) {
                let clientName = handle.replacingOccurrences(of: "client:", with: "")
                callerName = self.clients[clientName]
            } else {
                callerName = handle;
            }

            let callUpdate = CXCallUpdate()
            callUpdate.remoteHandle = callHandle
            callUpdate.localizedCallerName = callerName ?? self.clients["defaultCaller"] ?? self.defaultCaller
            callUpdate.supportsDTMF = false
            callUpdate.supportsHolding = true
            callUpdate.supportsGrouping = false
            callUpdate.supportsUngrouping = false
            callUpdate.hasVideo = false

            self.callKitProvider.reportCall(with: uuid, updated: callUpdate)
        }
    }

    /// Resolves the name shown on the call screen, per the Interpreting Parameters contract:
    /// `__TWI_CALLER_NAME` -> resolve(`__TWI_CALLER_ID`) -> phone number -> registered client ->
    /// default caller name.
    ///
    /// - Parameter handle: the raw `from`, e.g. `client:alice` or `+15551234567`.
    /// - Parameter params: the call's custom parameters.
    func resolveCallerName(handle: String, params: [String: Any]? = nil) -> String {
        if let name = params?["__TWI_CALLER_NAME"] as? String, !name.isEmpty {
            return name
        }
        if let id = params?["__TWI_CALLER_ID"] as? String, !id.isEmpty {
            return resolveRegisteredClient(id)
        }
        if handle.isEmpty {
            return defaultCallerName
        }
        // A number is shown as-is; only client identities are looked up.
        if !handle.hasPrefix("client:") {
            return handle
        }
        return resolveRegisteredClient(handle)
    }

    /// Registered client name for an id, or the default caller name if it is not registered.
    private func resolveRegisteredClient(_ id: String) -> String {
        let clientId = id.replacingOccurrences(of: "client:", with: "")
        return clients[clientId] ?? defaultCallerName
    }

    /// The configured default caller name, falling back to the built-in "Unknown Caller".
    private var defaultCallerName: String {
        clients["defaultCaller"] ?? defaultCaller
    }

    /// Whether a handle is a dialable number rather than a client identity.
    private func isPhoneNumber(_ handle: String) -> Bool {
        if handle.hasPrefix("client:") { return false }
        let digits = handle.hasPrefix("+") ? String(handle.dropFirst()) : handle
        return !digits.isEmpty && digits.allSatisfy { $0.isNumber }
    }

    /// The name shown for an incoming call, as chosen with `setIncomingCallDisplay`: the caller (the
    /// default), the caller then the recipient (e.g. "+15551234567 · Sales") or only the recipient.
    /// The recipient's name is `__TWI_RECIPIENT_NAME` -> registered client of `__TWI_RECIPIENT_ID` ->
    /// registered client of `to`; without one, only the caller is shown.
    ///
    /// - Parameter caller: the caller's name.
    /// - Parameter to: the raw `to` of the call invite, e.g. `client:alice`.
    /// - Parameter params: the call's custom parameters.
    func incomingDisplayName(_ caller: String, to: String, params: [String: Any]?) -> String {
        let display = UserDefaults.standard.string(forKey: incomingCallDisplayKey) ?? "caller"
        guard display != "caller" else { return caller }
        // Each step only applies when the one before it gives no name, as on Android.
        var recipient = params?["__TWI_RECIPIENT_NAME"] as? String
        if recipient?.isEmpty ?? true, let id = params?["__TWI_RECIPIENT_ID"] as? String, !id.isEmpty {
            recipient = clients[id.replacingOccurrences(of: "client:", with: "")]
        }
        if recipient?.isEmpty ?? true, to.hasPrefix("client:") {
            recipient = clients[String(to.dropFirst("client:".count))]
        }
        guard let recipient = recipient, !recipient.isEmpty else { return caller }
        return display == "recipient" ? recipient : "\(caller) · \(recipient)"
    }

    func reportIncomingCall(from: String, to: String = "", uuid: UUID, params: [String: Any]? = nil) {
        // The handle is the raw identity; the display name is resolved separately.
        let callHandle = isPhoneNumber(from)
            ? CXHandle(type: .phoneNumber, value: from)
            : CXHandle(type: .generic, value: from.replacingOccurrences(of: "client:", with: ""))

        let callUpdate = CXCallUpdate()
        callUpdate.remoteHandle = callHandle
        callUpdate.localizedCallerName = incomingDisplayName(resolveCallerName(handle: from, params: params), to: to, params: params)
        callUpdate.supportsDTMF = true
        callUpdate.supportsHolding = true
        callUpdate.supportsGrouping = false
        callUpdate.supportsUngrouping = false
        callUpdate.hasVideo = false
        
        callKitProvider.reportNewIncomingCall(with: uuid, update: callUpdate) { error in
            if let error = error {
                self.sendPhoneCallEvents(description: "LOG|Failed to report incoming call successfully: \(error.localizedDescription).", isError: false)
                self.callKitProvider.reportCall(with: uuid, endedAt: Date(), reason: .failed)
                self.sendPhoneCallEvents(description: "Call Ended", isError: false)
            } else {
                self.sendPhoneCallEvents(description: "LOG|Incoming call successfully reported.", isError: false)
            }
        }
    }

    /// PushKit (iOS 13+) requires every VoIP push to report an incoming call to CallKit before the
    /// push completion handler runs, otherwise the system terminates the app and may stop delivering
    /// VoIP pushes. When a push is not a valid Twilio invite (so no real call is ever reported),
    /// report a placeholder call and immediately end it to satisfy the contract.
    func reportFailedIncomingCall() {
        let uuid = UUID()
        let callUpdate = CXCallUpdate()
        callUpdate.remoteHandle = CXHandle(type: .generic, value: defaultCaller)
        callUpdate.hasVideo = false
        callKitProvider.reportNewIncomingCall(with: uuid, update: callUpdate) { error in
            if let error = error {
                self.sendPhoneCallEvents(description: "LOG|Placeholder incoming call report failed: \(error.localizedDescription).", isError: false)
            }
            // End the placeholder immediately whether or not the report succeeded.
            self.callKitProvider.reportCall(with: uuid, endedAt: Date(), reason: .failed)
        }
    }
    
    func performEndCallAction(uuid: UUID) {
        
        self.sendPhoneCallEvents(description: "LOG|performEndCallAction method invoked", isError: false)
        
        // check if call is still active, preventing a race condition ending the call throwing an End Call Failed transaction error 4 error
        guard isCallActive(uuid: uuid) else {
            print("Call not found or already ended. Skipping end request.")
            self.sendPhoneCallEvents(description: "Call Ended", isError: false)
            return
        }
        
        let endCallAction = CXEndCallAction(call: uuid)
        let transaction = CXTransaction(action: endCallAction)
        
        callKitCallController.request(transaction) { error in
            if let error = error {
                self.sendPhoneCallEvents(description: "LOG|End Call Failed: \(error.localizedDescription).", isError: false)
            } else {
                self.sendPhoneCallEvents(description: "Call Ended", isError: false)
            }
        }
    }
    
    func performVoiceCall(uuid: UUID, client: String?, completionHandler: @escaping (Bool) -> Swift.Void) {
        guard let token = accessToken else {
            completionHandler(false)
            return
        }
        
        let connectOptions: ConnectOptions = ConnectOptions(accessToken: token) { (builder) in
            for (key, value) in self.callArgs {
                if (key != "From") {
                    builder.params[key] = "\(value)"
                }
            }
            builder.uuid = uuid
        }
        let theCall = TwilioVoiceSDK.connect(options: connectOptions, delegate: self)
        self.call = theCall
        self.customParameters = self.callArgs
            .filter { $0.key != "accessToken" }
            .mapValues { $0 as Any }
        self.callKitCompletionCallback = completionHandler
    }
    
    func performAnswerVoiceCall(uuid: UUID, completionHandler: @escaping (Bool) -> Swift.Void) {
        if let ci = self.callInvite {
            let acceptOptions: AcceptOptions = AcceptOptions(callInvite: ci) { (builder) in
                builder.uuid = ci.uuid
            }
            self.sendPhoneCallEvents(description: "LOG|performAnswerVoiceCall: answering call", isError: false)
            let theCall = ci.accept(options: acceptOptions, delegate: self)
            self.sendPhoneCallEvents(description: "Answer|\(theCall.from ?? "")|\(theCall.to ?? "")|Incoming\(formatCustomParams(params: ci.customParameters))", isError:false)
            self.call = theCall
            self.callKitCompletionCallback = completionHandler
            self.callInvite = nil
            
            guard #available(iOS 13, *) else {
                self.incomingPushHandled()
                return
            }
        } else {
            self.sendPhoneCallEvents(description: "LOG|No CallInvite matches the UUID", isError: false)
            completionHandler(false)
        }
    }
    
    public func onListen(withArguments arguments: Any?,
                         eventSink: @escaping FlutterEventSink) -> FlutterError? {
        self.eventSink = eventSink

        // Deliver anything raised before Dart subscribed (see sendEvent).
        let buffered = pendingEvents
        if !buffered.isEmpty {
            NSLog("Flushing \(buffered.count) buffered event(s)")
            pendingEvents.removeAll()
            DispatchQueue.main.async {
                buffered.forEach { eventSink($0) }
            }
        }

        if !buffered.contains(where: isCallStateEvent) {
            emitActiveCallState()
        }
        
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(CallDelegate.callDidDisconnect),
            name: NSNotification.Name(rawValue: "PhoneCallEvent"),
            object: nil)
        
        return nil
    }
    
    public func onCancel(withArguments arguments: Any?) -> FlutterError? {
        NotificationCenter.default.removeObserver(self)
        eventSink = nil
        return nil
    }
    
    /// Emits the current state of the call in progress, if any.
    private func emitActiveCallState() {
        if let activeCall = self.call, activeCall.state == .connected || activeCall.state == .reconnecting {
            let direction = self.callOutgoing ? "Outgoing" : "Incoming"
            let from = activeCall.from ?? ""
            let to = activeCall.to ?? ""
            NSLog("Emitting state of active call for the new listener")
            self.sendPhoneCallEvents(description: "Connected|\(from)|\(to)|\(direction)\(formatCustomParams(params: self.customParameters))", isError: false)

            if activeCall.isOnHold {
                self.sendPhoneCallEvents(description: "Hold", isError: false)
            }
            if activeCall.state == .reconnecting {
                self.sendPhoneCallEvents(description: "Reconnecting", isError: false)
            }
        } else if let invite = self.callInvite {
            let from = invite.from ?? ""
            NSLog("Emitting state of ringing call for the new listener")
            self.sendPhoneCallEvents(description: "Incoming|\(from)|\(invite.to)|Incoming\(formatCustomParams(params: invite.customParameters))", isError: false)
        }
    }

    private func sendPhoneCallEvents(description: String, isError: Bool) {
        NSLog(description)
        
        if isError
        {
            let err = FlutterError(code: "unavailable", message: description, details: nil);
            sendEvent(err)
        }
        else
        {
            sendEvent(description)
        }
    }
    
    private func sendEvent(_ event: Any) {
        guard let eventSink = eventSink else {
            if let message = event as? String {
                if isCallStateEvent(message) {
                    pendingEvents.removeAll(where: isCallStateEvent)
                }
                if pendingEvents.count >= maxPendingEvents {
                    pendingEvents.removeFirst()
                }
                pendingEvents.append(message)
            }
            return
        }
        DispatchQueue.main.async {
            eventSink(event)
        }
    }

    public func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse, withCompletionHandler completionHandler: @escaping () -> Void) {
        let userInfo = response.notification.request.content.userInfo

        if let type = userInfo["type"] as? String, type == "twilio-missed-call", let user = userInfo["From"] as? String{
            self.callTo = user
            if let to = userInfo["To"] as? String{
                self.identity = to
            }
            makeCall(to: callTo)
            completionHandler()
            self.sendPhoneCallEvents(description: "ReturningCall|\(identity)|\(user)|Outgoing", isError: false)
        }
    }

    public func userNotificationCenter(_ center: UNUserNotificationCenter,
                                willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        let userInfo = notification.request.content.userInfo
        if let type = userInfo["type"] as? String, type == "twilio-missed-call"{
            completionHandler([.alert])
        }
    }
    
}

extension UIWindow {
    func topMostViewController() -> UIViewController? {
        guard let rootViewController = self.rootViewController else {
            return nil
        }
        return topViewController(for: rootViewController)
    }
    
    func topViewController(for rootViewController: UIViewController?) -> UIViewController? {
        guard let rootViewController = rootViewController else {
            return nil
        }
        guard let presentedViewController = rootViewController.presentedViewController else {
            return rootViewController
        }
        switch presentedViewController {
        case is UINavigationController:
            let navigationController = presentedViewController as! UINavigationController
            return topViewController(for: navigationController.viewControllers.last)
        case is UITabBarController:
            let tabBarController = presentedViewController as! UITabBarController
            return topViewController(for: tabBarController.selectedViewController)
        default:
            return topViewController(for: presentedViewController)
        }
    }
}
extension UserDefaults {
    public func optionalBool(forKey defaultName: String) -> Bool? {
        if let value = value(forKey: defaultName) {
            return value as? Bool
        }
        return nil
    }
}
