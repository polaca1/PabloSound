import Foundation
import UniformTypeIdentifiers
import AVFoundation
import SwiftUI
import Combine
import AppKit
import CoreAudio
import AudioToolbox
import Darwin

func check(_ s: OSStatus, _ label: String) throws { if s != noErr { throw NSError(domain: label, code: Int(s)) } }
func propString(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
    var a = AudioObjectPropertyAddress(mSelector:selector, mScope:kAudioObjectPropertyScopeGlobal,mElement:kAudioObjectPropertyElementMain)
    var v: CFString?; var n=UInt32(MemoryLayout<CFString?>.size)
    guard AudioObjectGetPropertyData(id,&a,0,nil,&n,&v)==noErr else { return nil }; return v as String?
}
// A failed/partial HAL query is not evidence that a known endpoint disappeared.
struct DeviceScan {
    var outputs: [(AudioObjectID,String,String)] = []
    var complete = true
    func presence(_ left:String,_ right:String)->RoutePresence{
        let uids=Set(outputs.map{$0.2})
        if uids.contains(left) && uids.contains(right){return .present}
        return complete ? .missing : .unknown
    }
}
func scanDevices()->DeviceScan {
    var a=AudioObjectPropertyAddress(mSelector:kAudioHardwarePropertyDevices,mScope:kAudioObjectPropertyScopeGlobal,mElement:kAudioObjectPropertyElementMain)
    var n:UInt32=0;guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject),&a,0,nil,&n)==noErr,n%4==0 else{return DeviceScan(complete:false)}
    if n==0{return DeviceScan()}
    var ids=[AudioObjectID](repeating:0,count:Int(n)/4)
    guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject),&a,0,nil,&n,&ids)==noErr,n%4==0,Int(n)/4<=ids.count else{return DeviceScan(complete:false)}
    var scan=DeviceScan()
    for id in ids.prefix(Int(n)/4){
        guard let channels=outputChannelCountResult(id) else{scan.complete=false;continue}
        if channels==0{continue}
        guard let name=propString(id,kAudioObjectPropertyName),let uid=propString(id,kAudioDevicePropertyDeviceUID) else{scan.complete=false;continue}
        scan.outputs.append((id,name,uid))
    }
    return scan
}
func devices() -> [(AudioObjectID,String,String)] {scanDevices().outputs}
func outputChannelCountResult(_ id:AudioDeviceID)->Int?{
    var b=AudioObjectPropertyAddress(mSelector:kAudioDevicePropertyStreamConfiguration,mScope:kAudioObjectPropertyScopeOutput,mElement:kAudioObjectPropertyElementMain)
    if !AudioObjectHasProperty(id,&b){return propString(id,kAudioDevicePropertyDeviceUID)==nil ? nil : 0}
    var size:UInt32=0
    guard AudioObjectGetPropertyDataSize(id,&b,0,nil,&size)==noErr else{return nil}
    if size==0{return 0}
    guard size>=4 else{return nil}
    let capacity=size
    let p=UnsafeMutableRawPointer.allocate(byteCount:Int(capacity),alignment:MemoryLayout<AudioBufferList>.alignment);defer{p.deallocate()}
    guard AudioObjectGetPropertyData(id,&b,0,nil,&size,p)==noErr,size>=4,size<=capacity else{return nil}
    let list=UnsafeMutableAudioBufferListPointer(p.assumingMemoryBound(to:AudioBufferList.self))
    guard let bufferOffset=MemoryLayout<AudioBufferList>.offset(of:\.mBuffers) else{return nil}
    guard list.count==0 || (Int(size)>=bufferOffset && list.count<=(Int(size)-bufferOffset)/MemoryLayout<AudioBuffer>.stride) else{return nil}
    return list.reduce(0){$0+Int($1.mNumberChannels)}
}
func outputChannelCount(_ id:AudioDeviceID)->Int{outputChannelCountResult(id) ?? 0}
enum RoutePresence:Equatable{case present,missing,unknown}
enum RecoverableRouteFailure:Error,Equatable{
    case missing,enumeration
    var message:String{switch self{case .missing:return "Una salida de audio no está disponible. Audio normal restaurado.";case .enumeration:return "CoreAudio no responde. Audio normal restaurado."}}
}
/// Two verified misses, or three consecutive bad observations (including mixed/unknown), trigger safe fallback.
struct RouteHealth {
    private var bad=0,missing=0
    mutating func observe(_ presence:RoutePresence)->RecoverableRouteFailure?{
        if presence == .present{bad=0;missing=0;return nil}
        bad+=1;missing = presence == .missing ? missing+1 : 0
        if missing>=2{return .missing}
        if bad>=3{return presence == .missing ? .missing : .enumeration}
        return nil
    }
}
enum RecoveryAction:Equatable{case waiting,retry,expired,inactive}
/// Monotonic, bounded recovery. Never re-arms within an exhausted episode.
struct RouteRecovery {
    private(set) var waiting=false,attempts=0
    private var deadline:Double?,healthySince:Double?,stable=0
    mutating func resetStability(){stable=0}
    mutating func reset(){self=RouteRecovery()}
    mutating func begin(_ now:Double)->Bool{
        if deadline==nil{deadline=now+25}
        guard let deadline,now<deadline,attempts<2 else{waiting=false;return false}
        waiting=true;stable=0;healthySince=nil;return true
    }
    mutating func observe(valid:Bool,at now:Double)->RecoveryAction{
        guard waiting else{return .inactive}
        guard let deadline,now<deadline,attempts<2 else{waiting=false;return .expired}
        stable=valid ? stable+1 : 0
        guard stable>=2 else{return .waiting}
        waiting=false;attempts+=1;stable=0;return .retry
    }
    mutating func sessionActive(_ now:Double){healthySince=now}
    mutating func tickHealthy(_ now:Double){if let healthySince,now-healthySince>=30{reset()}}
}
final class ExteriorSetting:@unchecked Sendable{
    private let lock=NSLock();private var enabled:Bool
    init(_ initial:Bool){enabled=initial}
    func get()->Bool{lock.lock();defer{lock.unlock()};return enabled}
    func set(_ next:Bool){lock.lock();enabled=next;lock.unlock()}
}
final class CenterSetting:@unchecked Sendable{
    private let lock=NSLock();private var amount:Float
    init(_ initial:Float){amount=max(0,min(0.5,initial))}
    func get()->Float{lock.lock();defer{lock.unlock()};return amount}
    func set(_ next:Float){lock.lock();amount=max(0,min(0.5,next));lock.unlock()}
}
final class CenterExtractor{
    private let energyAlpha:Float,attack:Float,release:Float
    private var l2:Float=0,r2:Float=0,lr:Float=0,sl:Float=0,sr:Float=0,sc:Float=0,frames=0
    private var target:Float=0,gate:Float=0,level:Float=0
    init(rate:Double){
        energyAlpha=Float(1-exp(-64/(rate*0.045)))
        attack=Float(1-exp(-1/(rate*0.045)))
        release=Float(1-exp(-1/(rate*0.025)))
    }
    func reset(){l2=0;r2=0;lr=0;sl=0;sr=0;sc=0;frames=0;target=0;gate=0;level=0}
    func process(_ left:Float,_ right:Float,amount:Float)->Float{
        guard left.isFinite,right.isFinite else{return 0}
        let scale=max(1,abs(left),abs(right)),l=left/scale,r=right/scale
        sl+=l*l;sr+=r*r;sc+=l*r;frames+=1
        if frames>=64{
            l2+=energyAlpha*(sl/Float(frames)-l2)
            r2+=energyAlpha*(sr/Float(frames)-r2)
            lr+=energyAlpha*(sc/Float(frames)-lr)
            sl=0;sr=0;sc=0;frames=0
            let maximum=max(l2,r2),minimum=min(l2,r2)
            if minimum<1e-10 || maximum<1e-8{target=0}
            else{
                let corr=max(0,min(1,lr/sqrt(max(1e-20,l2*r2))))
                let balance=sqrt(max(0,min(1,minimum/maximum)))
                // Positive correlation and similar channel energy required.
                // No synthetic stereo or multiband filters; random/independent signals reject.
                target=max(0,min(1,(corr-0.25)/0.75))*max(0,min(1,(balance-0.15)/0.85))
            }
        }
        gate+=(target>gate ? attack:release)*(target-gate)
        level+=(amount>level ? attack:release)*(max(0,min(0.5,amount))-level)
        return (l+r)*0.5*gate*level
    }
}
func physicalFrame(_ sample:Float,outerChannel:Int,innerGain:Float,center:Float=0)->(Float,Float){
    // No crossfeed, no polarity inversion or gain above unity.
    let mix=max(0,min(1,innerGain))
    let inner=sample*mix+center*(1-mix)
    return outerChannel==0 ? (sample,inner):(inner,sample)
}
// Diagnostic counts/peaks only for explicitly triggered original synthetic tones.
struct ProbeStats {let id:UInt32,count:Int,peak:Float}
final class TestProbe:@unchecked Sendable {
    private let lock=NSLock()
    private var id:UInt32=0,start:Date?
    private var counts=[0,0],peaks:[Float]=[0,0],expectedPeaks:[Float]=[0,0]
    func begin()->UInt32{
        lock.lock();defer{lock.unlock()}
        id = id == UInt32.max ? 1:id+1;start=Date();counts=[0,0];peaks=[0,0];expectedPeaks=[0,0];return id
    }
    func currentID()->UInt32{lock.lock();defer{lock.unlock()};return start==nil ? 0:id}
    func expect(_ testID:UInt32,_ left:Float,_ right:Float){
        lock.lock();defer{lock.unlock()};guard testID==id,start != nil else{return}
        expectedPeaks[0]=max(expectedPeaks[0],left);expectedPeaks[1]=max(expectedPeaks[1],right)
    }
    func consumed(_ channel:Int,_ stats:ProbeStats){
        lock.lock();defer{lock.unlock()};guard stats.id==id,start != nil else{return}
        counts[channel]+=stats.count;peaks[channel]=max(peaks[channel],stats.peak)
    }
    func resultIfFinished()->[String:Any]?{
        lock.lock();defer{lock.unlock()};guard let start,Date().timeIntervalSince(start)>=3.4 else{return nil}
        self.start=nil
        func db(_ x:Float)->Any{x>0 ? Double(20*log10(x)) as Any:NSNull()}
        return ["leftSamplesConsumed":counts[0],"rightSamplesConsumed":counts[1],"leftQueuePeakDBFS":db(peaks[0]),"rightQueuePeakDBFS":db(peaks[1]),"leftEstimatedOutputPeakDBFS":db(expectedPeaks[0]),"rightEstimatedOutputPeakDBFS":db(expectedPeaks[1]),"syntheticOnly":true]
    }
    func cancel(){lock.lock();start=nil;lock.unlock()}
}
// Bounded local diagnostic state. No PCM, titles, processes, UIDs, paths or network.
final class DiagnosticStore:@unchecked Sendable {
    private let lock=NSLock()
    private var events:[[String:Any]]=[],snapshots:[[String:Any]]=[]
    private var queues:[[String:Any]]=[[:],[:]]
    private var sessionStart=Date(),tapState="inactivo",calibration:[String:Any]=["state":"no realizada"]
    private let launched=Date()
    static func stamp(_ date:Date=Date())->String{ISO8601DateFormatter().string(from:date)}
    static func safe(_ text:String)->String{
        // Only app-generated messages are used. Redact even if an error unexpectedly contains a pathname or identifier.
        if text.contains("/") || text.contains("@") || text.contains("://") || text.contains("\\"){return "Detalle omitido por privacidad"}
        return String(text.prefix(180))
    }
    func begin(){lock.lock();sessionStart=Date();queues=[[:],[:]];tapState="preparando";lock.unlock();event("sesión","Inicio de ruta")}
    func event(_ kind:String,_ detail:String,code:Int?=nil){
        lock.lock();defer{lock.unlock()}
        var entry:[String:Any]=["time":Self.stamp(),"category":Self.safe(kind),"message":Self.safe(detail)]
        if let code{entry["osStatusOrCode"]=code}
        events.append(entry);if events.count>160{events.removeFirst(events.count-160)}
    }
    func tap(_ state:String){lock.lock();tapState=Self.safe(state);lock.unlock();event("tap",state)}
    func queue(_ channel:Int,_ stats:[String:Any]){lock.lock();queues[channel]=stats;lock.unlock()}
    func snapshot(_ values:[String:Any]){
        lock.lock();defer{lock.unlock()}
        var row=values;row["time"]=Self.stamp();snapshots.append(row);if snapshots.count>90{snapshots.removeFirst(snapshots.count-90)}
    }
    func recordCalibration(_ state:String,difference:Double?=nil,remaining:Double?=nil){
        lock.lock();calibration=["time":Self.stamp(),"state":Self.safe(state)]
        if let difference{calibration["relativeDifferenceDB"]=difference}
        if let remaining{calibration["remainingRelativeDB"]=remaining}
        lock.unlock();event("calibración",state)
    }
    func json(config:[String:Any],version:String,os:String)->Data?{
        lock.lock();defer{lock.unlock()}
        let report:[String:Any]=["schema":"PabloSoundDiagnostic/1","generatedAt":Self.stamp(),"appVersion":version,"macOS":os,
            "sessionStartedAt":Self.stamp(sessionStart),"appUptimeSeconds":Int(Date().timeIntervalSince(launched)),
            "tapState":tapState,"configuration":config,"audioQueues":["left":queues[0],"right":queues[1]],
            "calibration":calibration,"recentEvents":events,"recentNumericSnapshots":snapshots,
            "privacy":"Solo métricas técnicas. Sin grabaciones, contenido, nombres de usuario, identificadores, direcciones ni red. Los niveles son dBFS, no SPL."]
        return try? JSONSerialization.data(withJSONObject:report,options:[.prettyPrinted,.sortedKeys])
    }
}
final class Ring {
    private var data=[Float](repeating:0,count:5760),centerData=[Float](repeating:0,count:5760),tags=[UInt32](repeating:0,count:5760)
    private var rd=0;private var wr=0;private var count=0;private let lock=NSLock()
    private var added=0,dropped=0,read=0,underruns=0,nonzero=0
    func statistics()->[String:Int]{lock.lock();defer{lock.unlock()};return ["framesReceived":added,"framesRead":read,"ringDrops":dropped,"underrunFrames":underruns,"nonzeroFramesRead":nonzero,"bufferedFrames":count]}

    func add(_ x:[Float],testID:UInt32=0,center:[Float]=[]){lock.lock();defer{lock.unlock()};added+=x.count;let hasCenter=center.count==x.count;for i in x.indices{if count==data.count{rd=(rd+1)%data.count;count-=1;dropped+=1};data[wr]=x[i];centerData[wr]=hasCenter ? center[i]:0;tags[wr]=testID;wr=(wr+1)%data.count;count+=1}}
    func read(_ p:UnsafeMutablePointer<Float>,_ n:Int,_ testID:UInt32,channels:Int=1,outerChannel:Int=0,innerFrom:Float=0,innerTo:Float=0)->ProbeStats?{
        lock.lock();defer{lock.unlock()}
        var samples=0;var peak:Float=0
        let step=(innerTo-innerFrom)/Float(max(1,n))
        var inner=innerFrom
        for i in 0..<n{
            var v:Float=0,c:Float=0
            if count>0{
                v=data[rd];c=centerData[rd];read+=1;if abs(v)>0.00000001{nonzero+=1}
                if testID != 0 && tags[rd]==testID && abs(v)>0.00000001{samples+=1;peak=max(peak,abs(v))}
                rd=(rd+1)%data.count;count-=1
            }else{underruns+=1}
            if channels==2{inner+=step;let frame=physicalFrame(v,outerChannel:outerChannel,innerGain:inner,center:c);p[i*2]=frame.0;p[i*2+1]=frame.1}
            else{p[i]=v}
        }
        return samples>0 ? ProbeStats(id:testID,count:samples,peak:peak):nil
    }
}
final class Speaker {
    let ring=Ring();var q:AudioQueueRef?
    let probe:TestProbe,channel:Int
    let diagnostic:DiagnosticStore
    let channels:Int,exterior:ExteriorSetting
    private var innerGain:Float=0
    private var queued:[UInt:ProbeStats]=[:];private let lock=NSLock()
    private var queueState="creada",queueBuffers=0,queueErrors=0,lastStatus:OSStatus=0,queueFrames=0
    func statistics()->[String:Any]{
        let r=ring.statistics();lock.lock();defer{lock.unlock()}
        var values:[String:Any]=r;values["queueState"]=queueState;values["outputChannels"]=channels;values["outerChannel"]=channels==2 ? (channel==0 ? "L":"R"):"mono";values["exteriorEnabled"]=channels==2 && exterior.get();values["buffersConsumed"]=queueBuffers;values["framesConsumed"]=queueFrames;values["queueErrors"]=queueErrors;values["lastEnqueueOSStatus"]=Int(lastStatus);return values
    }
    init(_ uid:String,_ rate:Double,_ probe:TestProbe,_ channel:Int,_ diagnostic:DiagnosticStore,stereo:Bool,exterior:ExteriorSetting) throws {
        self.probe=probe;self.channel=channel;self.diagnostic=diagnostic;self.channels=stereo ? 2:1;self.exterior=exterior
        self.innerGain=exterior.get() ? 0:1
        let frameBytes=UInt32(channels*4)
        var f=AudioStreamBasicDescription(mSampleRate:rate,mFormatID:kAudioFormatLinearPCM,mFormatFlags:kAudioFormatFlagIsFloat|kAudioFormatFlagIsPacked,mBytesPerPacket:frameBytes,mFramesPerPacket:1,mBytesPerFrame:frameBytes,mChannelsPerFrame:UInt32(channels),mBitsPerChannel:32,mReserved:0)
        try check(AudioQueueNewOutput(&f,{u,q,b in guard let u else{return};let me=Unmanaged<Speaker>.fromOpaque(u).takeUnretainedValue();me.fill(q,b)},Unmanaged.passUnretained(self).toOpaque(),nil,nil,0,&q),"New output")
        guard let q else{throw NSError(domain:"Audio queue",code:1)}
        var u:CFString=uid as CFString;try check(AudioQueueSetProperty(q,kAudioQueueProperty_CurrentDevice,&u,UInt32(MemoryLayout<CFString>.size)),"Set device")
        for _ in 0..<3{var b:AudioQueueBufferRef?;try check(AudioQueueAllocateBuffer(q,UInt32(Int(rate*0.012)*channels*4),&b),"Allocate");if let b{fill(q,b)}}
    }
    func start() throws{guard let q else{throw NSError(domain:"Audio queue",code:1)};try check(AudioQueueStart(q,nil),"Start speaker");lock.lock();queueState="activa";lock.unlock();diagnostic.event("AudioQueue",channel==0 ? "Izquierda iniciada":"Derecha iniciada")}
    func fill(_ q:AudioQueueRef,_ b:AudioQueueBufferRef){
        let key=UInt(bitPattern:b)
        lock.lock();let previous=queued.removeValue(forKey:key);lock.unlock()
        // The output callback means the preceding queue buffer was consumed.
        if let previous{probe.consumed(channel,previous)}
        let n=Int(b.pointee.mAudioDataBytesCapacity)/(channels*4)
        lock.lock();if queueState=="activa"{queueBuffers+=1;queueFrames+=n};lock.unlock()
        let nextInner:Float=exterior.get() ? 0:1
        let stats=ring.read(b.pointee.mAudioData.assumingMemoryBound(to:Float.self),n,probe.currentID(),channels:channels,outerChannel:channel,innerFrom:innerGain,innerTo:nextInner)
        innerGain=nextInner
        if let stats{
            lock.lock();queued[key]=stats;lock.unlock()
        }
        b.pointee.mAudioDataByteSize=UInt32(n*channels*4);let status=AudioQueueEnqueueBuffer(q,b,0,nil)
        if status != noErr{
            lock.lock();queueErrors+=1;let new=status != lastStatus;lastStatus=status;lock.unlock()
            if new{diagnostic.event("AudioQueue",channel==0 ? "Error de cola izquierda":"Error de cola derecha",code:Int(status))}
        }
    }
    deinit{if let q{AudioQueueStop(q,true);AudioQueueDispose(q,true)};lock.lock();queueState="detenida";lock.unlock();diagnostic.queue(channel,statistics())}
}
func objectForPID(_ pid:pid_t)->AudioObjectID {
    var a=AudioObjectPropertyAddress(mSelector:kAudioHardwarePropertyTranslatePIDToProcessObject,mScope:kAudioObjectPropertyScopeGlobal,mElement:kAudioObjectPropertyElementMain)
    var p=pid;var o:AudioObjectID=0;var n:UInt32=4
    _=AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject),&a,UInt32(MemoryLayout<pid_t>.size),&p,&n,&o);return o
}
// Determine stereo sides from macOS display arrangement, not monitor names.
struct ScreenRouting: Equatable, Sendable {
    let leftUID:String,rightUID:String,leftName:String,rightName:String
    let leftDisplay:UInt32,rightDisplay:UInt32
    let leftBuiltIn:Bool
}
func externalIsLeft(builtIn:CGRect,external:CGRect)->Bool?{
    let dx=external.midX-builtIn.midX
    let minWidth=min(builtIn.width,external.width)
    guard minWidth>0 else{return nil}
    let yOverlap=max(0,min(builtIn.maxY,external.maxY)-max(builtIn.minY,external.minY))
    // Reject stacked/mirrored layouts with effectively shared horizontal centers.
    let threshold=max(64,minWidth*(yOverlap<32 ? 0.35:0.20))
    guard abs(dx)>threshold else{return nil}
    return dx<0
}
func transportType(_ id:AudioObjectID)->UInt32{
    var addr=AudioObjectPropertyAddress(mSelector:kAudioDevicePropertyTransportType,mScope:kAudioObjectPropertyScopeGlobal,mElement:kAudioObjectPropertyElementMain)
    var type:UInt32=0,size:UInt32=4
    _=AudioObjectGetPropertyData(id,&addr,0,nil,&size,&type);return type
}
@MainActor func currentRouting(scan:DeviceScan?=nil)->(ScreenRouting?,String){
    let screens=NSScreen.screens
    guard screens.count==2 else{return (nil,"Se necesitan dos pantallas activas, una a cada lado.")}
    let known:[(NSScreen,UInt32,Bool)]=screens.compactMap{screen in
        guard let display=(screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value else{return nil}
        return(screen,display,CGDisplayIsBuiltin(display) != 0)
    }
    guard known.count==2,let builtIn=known.first(where:{$0.2}),let external=known.first(where:{!$0.2}) else{return (nil,"No se pudo identificar la pantalla integrada y la externa.")}
    guard let externalLeft=externalIsLeft(builtIn:builtIn.0.frame,external:external.0.frame) else{return(nil,"Posición vertical o reflejada: coloca una pantalla a cada lado.")}
    let outputs=(scan ?? scanDevices()).outputs
    guard let internalAudio=outputs.first(where:{$0.2=="BuiltInSpeakerDevice"}) else{return(nil,"No se encontraron los altavoces del Mac.")}
    let hdmi=outputs.filter{transportType($0.0)==kAudioDeviceTransportTypeHDMI || transportType($0.0)==kAudioDeviceTransportTypeDisplayPort}
    let normalized=external.0.localizedName.lowercased().trimmingCharacters(in:.whitespacesAndNewlines)
    let byName=hdmi.filter{$0.1.lowercased().trimmingCharacters(in:.whitespacesAndNewlines)==normalized}
    guard let externalAudio=byName.count==1 ? byName.first : (hdmi.count==1 ? hdmi.first:nil) else{return(nil,"No se pudo asociar la pantalla externa con una salida HDMI única.")}
    let monitorName=external.0.localizedName
    let laptopName=internalAudio.1
    if externalLeft{return(ScreenRouting(leftUID:externalAudio.2,rightUID:internalAudio.2,leftName:monitorName,rightName:laptopName,leftDisplay:external.1,rightDisplay:builtIn.1,leftBuiltIn:false),"")}
    return(ScreenRouting(leftUID:internalAudio.2,rightUID:externalAudio.2,leftName:laptopName,rightName:monitorName,leftDisplay:builtIn.1,rightDisplay:external.1,leftBuiltIn:true),"")
}
// Local stereo: never cross-mix original channels.
func routeSample(_ x:Float,_ y:Float,_ gain:Float)->(Float,Float){(x*gain,y*gain)}
// Hardware scalar/dB tracks macOS volume keys. HDMI lacks hardware gain.
enum StereoWidth:Int,CaseIterable,Identifiable {
    case natural=0,expanded=1,intense=2,extreme=3,ultra=4
    var id:Int{rawValue}
    var title:String{switch self{case .natural:return "Natural";case .expanded:return "Ampliado";case .intense:return "Intenso";case .extreme:return "Extremo";case .ultra:return "Ultra"}}
    var factor:Float{switch self{case .natural:return 1;case .expanded:return 1.8;case .intense:return 2.5;case .extreme:return 4;case .ultra:return 5}}
}
func expandStereo(_ l:Float,_ r:Float,_ requested:Float)->(Float,Float){
    guard l.isFinite,r.isFinite else{return(0,0)}
    let g=max(1,min(4,requested)),inputPeak=max(1,abs(l),abs(r))
    let x=l/inputPeak,y=r/inputPeak
    if g==1{return(x,y)}
    let m=(x+y)*0.5,s=(x-y)*0.5
    // Conservative fixed attenuation; no sample exceeds the original peak.
    return ((m+g*s)/g,(m-g*s)/g)
}
final class WidthSetting:@unchecked Sendable {
    private let lock=NSLock();private var value:Float
    init(_ initial:Float){value=initial}
    func get()->Float{lock.lock();defer{lock.unlock()};return value}
    func set(_ factor:Float){lock.lock();value=max(1,min(5,factor));lock.unlock()}
}
// Ultra: dominance-sensitive attenuation, independently in mid/high bands.
// Complementary crossover sums exactly to input when gains are all unity.
// No cross-feed, no synthetic phase inversion, no amplified bands.
enum UltraSensitivity:Int,CaseIterable,Identifiable,Sendable {
    case gentle=0,high=1,extreme=2
    var id:Int{rawValue}
    var title:String{switch self{case .gentle:return "Suave";case .high:return "Alta";case .extreme:return "Extrema"}}
    var threshold:Float{switch self{case .gentle:return 4;case .high:return 1.5;case .extreme:return 0.5}}
    var full:Float{switch self{case .gentle:return 12;case .high:return 5;case .extreme:return 3}}
    var limits:(Float,Float,Float,Float){switch self{
        case .gentle:return(12,16,18,20)
        case .high:return(16,18,21,22)
        case .extreme:return(18,22,24,24)
    }}
}
final class SensitivitySetting:@unchecked Sendable{
    private let lock=NSLock();private var value:UltraSensitivity
    init(_ initial:UltraSensitivity){value=initial}
    func get()->UltraSensitivity{lock.lock();defer{lock.unlock()};return value}
    func set(_ next:UltraSensitivity){lock.lock();value=next;lock.unlock()}
}
struct BandDuck {
    var energyL:Float=0,energyR:Float=0,sumL:Float=0,sumR:Float=0
    var targetL:Float=1,targetR:Float=1,gainL:Float=1,gainR:Float=1
    var frames=0
    mutating func step(_ l:Float,_ r:Float,energyAlpha:Float,attack:Float,release:Float,maxDB:Float,threshold:Float,full:Float)->(Float,Float){
        sumL+=l*l;sumR+=r*r;frames+=1
        if frames>=64{
            energyL+=energyAlpha*(sumL/Float(frames)-energyL)
            energyR+=energyAlpha*(sumR/Float(frames)-energyR);sumL=0;sumR=0;frames=0
            let floor:Float=0.0000000001
            if max(energyL,energyR)<floor*4 {targetL=1;targetR=1}
            else {
                let difference=10*log10((energyL+floor)/(energyR+floor))
                let amount=max(0,min(1,(abs(difference)-threshold)/(full-threshold)))
                let attenuation=pow(10,-maxDB*amount/20)
                targetL=difference < -threshold ? attenuation:1
                targetR=difference > threshold ? attenuation:1
            }
        }
        gainL+=(targetL<gainL ? attack:release)*(targetL-gainL)
        gainR+=(targetR<gainR ? attack:release)*(targetR-gainR)
        return(l*gainL,r*gainR)
    }
    var attenuation:(Float,Float){(-20*log10(max(0.05,gainL)),-20*log10(max(0.05,gainR)))}
}
final class UltraProcessor {
    private let a0:Float,a1:Float,a2:Float,a3:Float,energyAlpha:Float,attack:Float,release:Float
    private var l0:Float=0,r0:Float=0,l1:Float=0,r1:Float=0,l2:Float=0,r2:Float=0,l3:Float=0,r3:Float=0
    private var b1=BandDuck(),b2=BandDuck(),b3=BandDuck(),b4=BandDuck();private var active=false
    init(rate:Double){
        func alpha(_ hz:Double)->Float{Float(1-exp(-2*Double.pi*hz/rate))}
        a0=alpha(160);a1=alpha(400);a2=alpha(1000);a3=alpha(2500)
        energyAlpha=Float(1-exp(-64/(rate*0.040)))
        attack=Float(1-exp(-1/(rate*0.025)));release=Float(1-exp(-1/(rate*0.28)))
    }
    func bypass(){active=false}
    func process(_ left:Float,_ right:Float,_ sensitivity:UltraSensitivity = .extreme)->(Float,Float){
        guard left.isFinite,right.isFinite else{return(0,0)}
        if !active{l0=0;r0=0;l1=0;r1=0;l2=0;r2=0;l3=0;r3=0;b1=BandDuck();b2=BandDuck();b3=BandDuck();b4=BandDuck();active=true}
        let scale=max(1,abs(left),abs(right)),l=left/scale,r=right/scale
        l0+=a0*(l-l0);r0+=a0*(r-r0);l1+=a1*(l-l1);r1+=a1*(r-r1)
        l2+=a2*(l-l2);r2+=a2*(r-r2);l3+=a3*(l-l3);r3+=a3*(r-r3)
        let limits=sensitivity.limits,t=sensitivity.threshold,f=sensitivity.full
        let v1=b1.step(l1-l0,r1-r0,energyAlpha:energyAlpha,attack:attack,release:release,maxDB:limits.0,threshold:t,full:f)
        let v2=b2.step(l2-l1,r2-r1,energyAlpha:energyAlpha,attack:attack,release:release,maxDB:limits.1,threshold:t,full:f)
        let v3=b3.step(l3-l2,r3-r2,energyAlpha:energyAlpha,attack:attack,release:release,maxDB:limits.2,threshold:t,full:f)
        let v4=b4.step(l-l3,r-r3,energyAlpha:energyAlpha,attack:attack,release:release,maxDB:limits.3,threshold:t,full:f)
        return(l0+v1.0+v2.0+v3.0+v4.0,r0+v1.1+v2.1+v3.1+v4.1)
    }
    var perBand:[(Float,Float)]{active ? [b1.attenuation,b2.attenuation,b3.attenuation,b4.attenuation]:[(0,0),(0,0),(0,0),(0,0)]}
    var attenuation:(Float,Float){
        let b=perBand;return(b.map{$0.0}.max() ?? 0,b.map{$0.1}.max() ?? 0)
    }
}
func ultraBlockHeadroom(inputPeak:Float,outputPeak:Float)->Float{
    guard outputPeak>0 else{return 1}
    return max(0,min(1,min(1,inputPeak)/outputPeak))
}
final class UltraActivity:@unchecked Sendable{
    private let lock=NSLock()
    private var current:[(Float,Float)]=[(0,0),(0,0),(0,0),(0,0)]
    private var frames:Int=0,activated:Int=0
    private var maxDB:Double=0,sumDB:Double=0
    private var bandActive=[Int](repeating:0,count:4),bandMax=[Double](repeating:0,count:4),bandSum=[Double](repeating:0,count:4)
    func reset(){lock.lock();defer{lock.unlock()};current=[(0,0),(0,0),(0,0),(0,0)];frames=0;activated=0;maxDB=0;sumDB=0;bandActive=[0,0,0,0];bandMax=[0,0,0,0];bandSum=[0,0,0,0]}
    func record(_ bands:[(Float,Float)],frameCount:Int,hasSignal:Bool){
        lock.lock();defer{lock.unlock()}
        guard bands.count==4 else{return};current=bands
        guard hasSignal,frameCount>0 else{return}
        frames+=frameCount
        var blockMax=0.0
        for i in 0..<4{
            let d=Double(max(bands[i].0,bands[i].1))
            if d>=1{bandActive[i]+=frameCount}
            bandMax[i]=max(bandMax[i],d);bandSum[i]+=d*Double(frameCount);blockMax=max(blockMax,d)
        }
        if blockMax>=1{activated+=frameCount};maxDB=max(maxDB,blockMax);sumDB+=blockMax*Double(frameCount)
    }
    func get()->(Float,Float){lock.lock();defer{lock.unlock()};return(current.map{$0.0}.max() ?? 0,current.map{$0.1}.max() ?? 0)}
    func report()->[String:Any]{
        lock.lock();defer{lock.unlock()}
        let denominator=Double(max(frames,1)),names=["160-400Hz","400-1000Hz","1000-2500Hz","2500Hz+"]
        let bands=(0..<4).map{i-> [String:Any] in ["band":names[i],"currentLeftDB":Double(current[i].0),"currentRightDB":Double(current[i].1),
            "activePercent":100*Double(bandActive[i])/denominator,"maxAttenuationDB":bandMax[i],"averageAttenuationDB":bandSum[i]/denominator]}
        return ["analyzedSignalFrames":frames,"activationPercent":100*Double(activated)/denominator,"maxAttenuationDB":maxDB,"averageAttenuationDB":sumDB/denominator,"bands":bands]
    }
}
struct NativeVolume {
    let scalar:Float,db:Float,muted:Bool,defaultIsBuiltIn:Bool
    var linear:Float{muted || scalar<=0.0001 ? 0:max(0,min(1,pow(10,db/20)))}
}
func builtInAudioID()->AudioDeviceID?{devices().first(where:{$0.2=="BuiltInSpeakerDevice"})?.0}
func outputAddress(_ selector:AudioObjectPropertySelector)->AudioObjectPropertyAddress{
    AudioObjectPropertyAddress(mSelector:selector,mScope:kAudioDevicePropertyScopeOutput,mElement:kAudioObjectPropertyElementMain)
}
func nativeVolume(_ id:AudioDeviceID)->NativeVolume?{
    var scalar:Float32=0,db:Float32=0,n:UInt32=4
    var a=outputAddress(kAudioDevicePropertyVolumeScalar),settable:DarwinBoolean=false
    guard AudioObjectGetPropertyData(id,&a,0,nil,&n,&scalar)==noErr,
          AudioObjectIsPropertySettable(id,&a,&settable)==noErr,settable.boolValue else{return nil}
    a=outputAddress(kAudioDevicePropertyVolumeDecibels)
    guard AudioObjectGetPropertyData(id,&a,0,nil,&n,&db)==noErr else{return nil}
    var mute:UInt32=0;a=outputAddress(kAudioDevicePropertyMute)
    guard AudioObjectGetPropertyData(id,&a,0,nil,&n,&mute)==noErr else{return nil}
    var defaultID:AudioDeviceID=0;a=AudioObjectPropertyAddress(mSelector:kAudioHardwarePropertyDefaultOutputDevice,mScope:kAudioObjectPropertyScopeGlobal,mElement:kAudioObjectPropertyElementMain)
    _=AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject),&a,0,nil,&n,&defaultID)
    return NativeVolume(scalar:scalar,db:db.isFinite ? db : -100,muted:mute != 0,defaultIsBuiltIn:defaultID==id)
}
func writeNativeVolume(_ id:AudioDeviceID,_ value:Double)->Bool{
    var a=outputAddress(kAudioDevicePropertyVolumeScalar),v=Float32(max(0,min(1,value)))
    return AudioObjectSetPropertyData(id,&a,0,nil,4,&v)==noErr
}
struct RoutedGain:Sendable {
    let left:Float,right:Float,leftMeter:Float,rightMeter:Float
}
func calibratedGain(master:Float,native:NativeVolume?,leftBuiltIn:Bool,macTrim:Double,monitorTrim:Double)->RoutedGain{
    let macCalibration=Float(pow(10,max(-18,min(0,macTrim))/20))
    let monitorCalibration=Float(pow(10,max(-18,min(0,monitorTrim))/20))
    let h=native?.linear ?? max(0,min(1,master))
    // Native Mac path already applies hardware attenuation h; don't apply twice.
    let macDSP:Float=(native != nil ? (h>0 ? 1:0):h)*macCalibration*0.8
    let monitorDSP=h*monitorCalibration*0.8
    let macMeter=native != nil ? h:1
    return leftBuiltIn ? RoutedGain(left:macDSP,right:monitorDSP,leftMeter:macMeter,rightMeter:1):
        RoutedGain(left:monitorDSP,right:macDSP,leftMeter:1,rightMeter:macMeter)
}
final class Gain: @unchecked Sendable {
    private var value=RoutedGain(left:0,right:0,leftMeter:1,rightMeter:1);private let lock=NSLock()
    func get()->RoutedGain{lock.lock();defer{lock.unlock()};return value}
    func set(_ x:RoutedGain){lock.lock();value=x;lock.unlock()}
}
final class TestTone: @unchecked Sendable {
    private let lock=NSLock();private var frame:Int?=nil;private var id:UInt32=0;private var demoFactor:Float=1
    func start(_ testID:UInt32){lock.lock();frame=0;id=testID;demoFactor=1;lock.unlock()}
    func startFour(){lock.lock();frame=0;id=0;demoFactor=0;lock.unlock()}
    func four(_ frame:Int,_ rate:Double)->(Float,Float,Float,Float){
        let t=Double(frame)/rate,which=Int(t/0.9),within=t-Double(which)*0.9
        guard which<4,within<0.58 else{return(0,0,0,0)}
        let env=max(0,min(1,within/0.04,(0.58-within)/0.07))
        let tone=Float(sin(2*Double.pi*550*within)*env*0.10)
        switch which{case 0:return(tone,0,0,0);case 1:return(0,tone,0,0);case 2:return(0,0,tone,0);default:return(0,0,0,tone)}
    }
    func startDemo(_ factor:Float){lock.lock();frame=0;id=0;demoFactor=max(1,min(5,factor));lock.unlock()}
    func reserve(_ count:Int,_ rate:Double)->(frame:Int,id:UInt32,demoFactor:Float)?{
        lock.lock();defer{lock.unlock()};guard let start=frame else{return nil}
        frame=start+count<Int(rate*(id==0 ? 3.6:2.8)) ? start+count:nil
        return(start,id,demoFactor)
    }
    func sample(_ frame:Int,_ rate:Double,_ volume:Float)->(Float,Float){
        let t=Double(frame)/rate,which=Int(t/1.4),within=t-Double(which)*1.4
        guard which<2,within<0.7 else{return(0,0)}
        let env=max(0,min(1,within/0.04,(0.7-within)/0.07))
        let tone=Float(sin(2*Double.pi*550*within)*env*0.18)*volume
        return which==0 ? (tone,0):(0,tone)
    }
    func demo(_ frame:Int,_ rate:Double,_ width:Float)->((Float,Float),Float){
        let time=Double(frame)/rate
        let natural=time<1.4,within=natural ? time:time-2.0
        guard within>=0,within<1.4 else{return((0,0),1)}
        let env=max(0,min(1,within/0.06,(1.4-within)/0.08))
        // Ultra comparison uses the same alternating dominant L/R input twice.
        if width>4.5 {
            let sound=Float(sin(2*Double.pi*1100*within)*0.18*env)
            let pair:(Float,Float)=within<0.7 ? (sound*0.8,sound*0.2):(sound*0.2,sound*0.8)
            return(pair,natural ? 1:width)
        }
        let m=Float(sin(2*Double.pi*440*within)*0.10*env)
        let side=Float(sin(2*Double.pi*660*within)*0.07*env)
        return((m+side,m-side),natural ? 1:width)
    }
}
// A short, consent-gated measurement. No audio files: only sums, counts and peaks.
struct CalibrationRecommendation {
    let macTrim:Double,monitorTrim:Double,difference:Double,louder:String,remaining:Double
    var changed:Bool{difference>=1 && remaining<difference}
}
func recommendCalibration(powers:[Double],counts:[Int],peaks:[Float],leftBuiltIn:Bool,macTrim:Double,monitorTrim:Double)->Result<CalibrationRecommendation,NSError>{
    func fail(_ message:String)->Result<CalibrationRecommendation,NSError>{.failure(NSError(domain:message,code:1))}
    guard powers.count==5,counts.count==5,peaks.count==5,counts.allSatisfy({$0>=8000}) else{return fail("No hay suficientes muestras. Repite con las pantallas activas.")}
    guard peaks.allSatisfy({$0<0.95}),powers.allSatisfy({$0.isFinite}) else{return fail("El micrófono saturó. Reduce el volumen y repite.")}
    let noise=powers[0]
    guard powers.dropFirst().allSatisfy({$0>max(0.00000032,noise*4)}) else{return fail("La señal es demasiado baja o el ruido ambiente demasiado alto. Repite en silencio.")}
    let clean=powers.map{max(0.00000001,$0-noise)}
    let first=10*log10(clean[1]/clean[2]),second=10*log10(clean[4]/clean[3])
    guard abs(first-second)<=2.5 else{return fail("Las dos mediciones no coinciden. Evita moverte o hablar y repite.")}
    let db=(first+second)/2,difference=abs(db)
    if difference<1{return .success(CalibrationRecommendation(macTrim:macTrim,monitorTrim:monitorTrim,difference:difference,louder:"Ninguno",remaining:difference))}
    let macLouder=(db>0)==leftBuiltIn
    var newMac=macTrim,newMonitor=monitorTrim
    // Conservative maximum correction per measurement; never compound large blind reductions.
    let amount=min(6,(difference*2).rounded()/2)
    if macLouder{newMac=max(-18,macTrim-amount)}else{newMonitor=max(-18,monitorTrim-amount)}
    let reduction=macLouder ? macTrim-newMac:monitorTrim-newMonitor
    return .success(CalibrationRecommendation(macTrim:newMac,monitorTrim:newMonitor,difference:difference,louder:macLouder ? "Mac":"Monitor",remaining:max(0,difference-reduction)))
}
final class CalibrationMeasurement:@unchecked Sendable {
    private let lock=NSLock()
    private var start:UInt64?
    private var sums:[Double]=[0,0,0,0,0],counts:[Int]=[0,0,0,0,0],peaks:[Float]=[0,0,0,0,0]
    func begin(){lock.lock();start=DispatchTime.now().uptimeNanoseconds;sums=[0,0,0,0,0];counts=[0,0,0,0,0];peaks=[0,0,0,0,0];lock.unlock()}
    func cancel(){lock.lock();start=nil;sums=[0,0,0,0,0];counts=[0,0,0,0,0];peaks=[0,0,0,0,0];lock.unlock()}
    func elapsed()->Double?{
        lock.lock();defer{lock.unlock()}
        guard let start else{return nil}
        return Double(DispatchTime.now().uptimeNanoseconds-start)/1e9
    }
    private func white(_ x:UInt32)->Double{
        var v=x &+ 0x9e3779b9;v ^= v >> 16;v = v &* 0x7feb352d;v ^= v >> 15;v = v &* 0x846ca68b;v ^= v >> 16
        return Double(v)/Double(UInt32.max)*2-1
    }
    func signal(at t:Double,rate:Double)->(Float,Float){
        let section:Int,local:Double
        if t>=1,t<2.2{section=1;local=t-1}
        else if t>=2.8,t<4.0{section=2;local=t-2.8}
        else if t>=4.6,t<5.8{section=2;local=t-4.6}
        else if t>=6.4,t<7.6{section=1;local=t-6.4}
        else{return(0,0)}
        let env=max(0,min(1,local/0.1,(1.2-local)/0.12)),index=UInt32(max(0,local*rate))
        // Deterministic original octave-summed noise, identical in both turns.
        var sum=0.0
        for shift in 0..<6{sum+=white((index >> shift) &+ UInt32(shift)*10091)}
        let x=Float(sum/6*0.18*env)
        return section==1 ? (x,0):(0,x)
    }
    func accumulate(_ buffer:AVAudioPCMBuffer){
        guard let t=elapsed(),let samples=buffer.floatChannelData else{return}
        let frames=Int(buffer.frameLength),channels=Int(buffer.format.channelCount);guard frames>0,channels>0 else{return}
        // Ignore transients and use silence before, between and after the noise.
        let midpoint=t-Double(frames)/(2*buffer.format.sampleRate)
        let stage:Int
        if (midpoint>=0.2 && midpoint<=0.8)||(midpoint>=2.55 && midpoint<=2.75)||(midpoint>=4.35 && midpoint<=4.55)||(midpoint>=6.15 && midpoint<=6.35)||(midpoint>=7.95 && midpoint<=8.15){stage=0}
        else if midpoint>=1.4 && midpoint<=2.0{stage=1}
        else if midpoint>=3.2 && midpoint<=3.8{stage=2}
        else if midpoint>=5.0 && midpoint<=5.6{stage=3}
        else if midpoint>=6.8 && midpoint<=7.4{stage=4}
        else{return}
        var sum=0.0,peak:Float=0
        for c in 0..<channels{for i in 0..<frames{let v=samples[c][i];sum+=Double(v*v);peak=max(peak,abs(v))}}
        lock.lock();defer{lock.unlock()}
        guard start != nil else{return}
        sums[stage]+=sum;counts[stage]+=frames*channels;peaks[stage]=max(peaks[stage],peak)
    }
    func finish()->([Double],[Int],[Float]){
        lock.lock();defer{lock.unlock()}
        let p=(0..<5).map{counts[$0]>0 ? sums[$0]/Double(counts[$0]):0}
        let result=(p,counts,peaks);start=nil;sums=[0,0,0,0,0];counts=[0,0,0,0,0];peaks=[0,0,0,0,0];return result
    }
}
final class MeterAccumulator: @unchecked Sendable {
    private let lock=NSLock()
    private var sums:[Double]=[0,0],peaks:[Float]=[0,0],count=0
    func add(_ n:Int,_ energy:[Double],_ peak:[Float]){
        guard n>0 else{return};lock.lock();defer{lock.unlock()}
        count+=n;for i in 0..<2{sums[i]+=energy[i];peaks[i]=max(peaks[i],peak[i])}
    }
    func snapshot()->([Float],[Float]){
        lock.lock();defer{lock.unlock()}
        let rms=count>0 ? sums.map{Float(sqrt($0/Double(count)))}:[0,0],peak=peaks
        sums=[0,0];peaks=[0,0];count=0;return(rms,peak)
    }
}
final class SessionControl: @unchecked Sendable {
    let stopSem=DispatchSemaphore(value:0);private let lock=NSLock();private var stopping=false
    func stop(){lock.lock();stopping=true;lock.unlock();stopSem.signal()}
    var stopped:Bool{lock.lock();defer{lock.unlock()};return stopping}
    func check() throws{if stopped{throw NSError(domain:"Sesión detenida",code:1)}}
}
func runAudio(mapping:ScreenRouting,control:SessionControl,gain:Gain,tone:TestTone,meters:MeterAccumulator,sourceMeters:MeterAccumulator,calibration:CalibrationMeasurement,probe:TestProbe,width:WidthSetting,ultraActivity:UltraActivity,sensitivity:SensitivitySetting,exterior:ExteriorSetting,center:CenterSetting,diagnostic:DiagnosticStore,status:@escaping(String)->Void) throws {
    let scan=scanDevices(),devs=scan.outputs
    guard let left=devs.first(where:{$0.2==mapping.leftUID}),let right=devs.first(where:{$0.2==mapping.rightUID}) else{
        throw scan.complete ? RecoverableRouteFailure.missing : RecoverableRouteFailure.enumeration
    }
    try control.check()
    diagnostic.tap("preparando")
    status("Preparando audio del sistema…")
    let selfID=objectForPID(getpid());guard selfID != 0 else{throw NSError(domain:"No se encontró el proceso de audio.",code:1)}
    let tap=CATapDescription(stereoGlobalTapButExcludeProcesses:[selfID])
    tap.name="Pablo Sound · estéreo local";tap.isPrivate=true;tap.muteBehavior = .mutedWhenTapped
    var tid:AudioObjectID=0;try check(AudioHardwareCreateProcessTap(tap,&tid),"Permiso de audio del sistema")
    defer{AudioHardwareDestroyProcessTap(tid);diagnostic.tap("restaurado")}
    var format=AudioStreamBasicDescription()
    var a=AudioObjectPropertyAddress(mSelector:kAudioTapPropertyFormat,mScope:kAudioObjectPropertyScopeGlobal,mElement:kAudioObjectPropertyElementMain)
    var n=UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
    try check(AudioObjectGetPropertyData(tid,&a,0,nil,&n,&format),"Formato de audio")
    guard format.mSampleRate>=44100,format.mSampleRate<=96000,format.mChannelsPerFrame==2,format.mBitsPerChannel==32,format.mFormatFlags&kAudioFormatFlagIsFloat != 0 else{throw NSError(domain:"Formato estéreo no compatible",code:1)}
    try control.check()
    let rate=format.mSampleRate
    let ultra=UltraProcessor(rate:rate)
    let centerExtractor=CenterExtractor(rate:rate)
    diagnostic.event("formato","PCM estéreo Float, frecuencia "+String(Int(rate)))
    let stereo=outputChannelCount(left.0)==2 && outputChannelCount(right.0)==2
    diagnostic.event("canales físicos",stereo ? "Ambos dispositivos: PCM estéreo L/R":"Salida no estéreo: se usa mono por dispositivo")
    let l=try Speaker(left.2,rate,probe,0,diagnostic,stereo:stereo,exterior:exterior)
    let r=try Speaker(right.2,rate,probe,1,diagnostic,stereo:stereo,exterior:exterior)
    let agg:[String:Any]=[kAudioAggregateDeviceNameKey:"Pablo Sound Tap",kAudioAggregateDeviceUIDKey:UUID().uuidString,kAudioAggregateDeviceIsPrivateKey:true,kAudioAggregateDeviceTapAutoStartKey:true,kAudioAggregateDeviceTapListKey:[[kAudioSubTapUIDKey:tap.uuid.uuidString,kAudioSubTapDriftCompensationKey:true]]]
    var aid:AudioObjectID=0;try check(AudioHardwareCreateAggregateDevice(agg as CFDictionary,&aid),"Dispositivo agregado privado")
    defer{AudioHardwareDestroyAggregateDevice(aid)}
    let interleaved=format.mFormatFlags&kAudioFormatFlagIsNonInterleaved==0
    var io:AudioDeviceIOProcID?
    diagnostic.tap("esperando autorización o lectura");status("Preparando audio · acepta el permiso de macOS si aparece…")
    try check(AudioDeviceCreateIOProcIDWithBlock(&io,aid,DispatchQueue(label:"pablosound.capture"),{_,input,_,_,_ in
        let buffers=UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating:input))
        guard let b=buffers.first,let bytes=b.mData else{return}
        let p=bytes.assumingMemoryBound(to:Float.self);let pRight:UnsafeMutablePointer<Float>?
        if interleaved{pRight=nil}else{guard buffers.count>=2,let r=buffers[1].mData else{return};pRight=r.assumingMemoryBound(to:Float.self)}
        let count=interleaved ? Int(b.mDataByteSize)/8 : min(Int(b.mDataByteSize),Int(buffers[1].mDataByteSize))/4
        let volume=gain.get(),testFrame=tone.reserve(count,rate),calibrationTime=calibration.elapsed(),widthFactor=width.get(),preset=sensitivity.get(),centerLevel=stereo && exterior.get() ? center.get():0
        // A truly mono input block bypasses Ultra even after a stereo passage.
        // This avoids dragging an old dominance envelope into identical L/R.
        var exactMono=widthFactor>4.5 && testFrame==nil && calibrationTime==nil
        if exactMono{
            for i in 0..<count{
                let x=interleaved ? p[i*2]:p[i],y=interleaved ? p[i*2+1]:pRight![i]
                if abs(x-y)>0.0000001{exactMono=false;break}
            }
        }
        var left=[Float]();var right=[Float]();left.reserveCapacity(count);right.reserveCapacity(count)
        var centerLeft=[Float](),centerRight=[Float]();centerLeft.reserveCapacity(count);centerRight.reserveCapacity(count)
        let fourTest=testFrame?.demoFactor==0
        let liveCenter=stereo && testFrame==nil && calibrationTime==nil
        if !liveCenter{centerExtractor.reset()}
        var energy:[Double]=[0,0];var peak:[Float]=[0,0];var sourceEnergy:[Double]=[0,0];var sourcePeak:[Float]=[0,0];var candidatePeak:Float=0,usesUltra=false
        for i in 0..<count{
            let x=interleaved ? p[i*2]:p[i], y=interleaved ? p[i*2+1]:pRight![i]
            let raw:(Float,Float),factor:Float
            var testCenterL:Float=0,testCenterR:Float=0
            if let time=calibrationTime{raw=calibration.signal(at:time+Double(i)/rate,rate:rate);factor=1}
            else if let test=testFrame{
                if fourTest{
                    let four=tone.four(test.frame+i,rate)
                    raw=(four.0,four.3);factor=1;testCenterL=four.1;testCenterR=four.2
                }else if test.id==0{let demo=tone.demo(test.frame+i,rate,test.demoFactor);raw=demo.0;factor=demo.1}
                else{raw=tone.sample(test.frame+i,rate,1);factor=1}
            }else{raw=(x,y);factor=exactMono ? 1:widthFactor}
            sourceEnergy[0]+=Double(raw.0*raw.0);sourceEnergy[1]+=Double(raw.1*raw.1);sourcePeak[0]=max(sourcePeak[0],abs(raw.0));sourcePeak[1]=max(sourcePeak[1],abs(raw.1))
            let processed:(Float,Float)
            if factor>4.5{usesUltra=true;processed=ultra.process(raw.0,raw.1,preset)}
            else{ultra.bypass();processed=expandStereo(raw.0,raw.1,factor)}
            left.append(processed.0);right.append(processed.1)
            // Center is the same extracted common signal before individual device calibration.
            // Test/calibration silence prevents residual center during L/R probes.
            let shared=liveCenter ? centerExtractor.process(raw.0,raw.1,amount:centerLevel):0
            centerLeft.append(fourTest ? testCenterL:shared);centerRight.append(fourTest ? testCenterR:shared)
            candidatePeak=max(candidatePeak,abs(processed.0),abs(processed.1))
        }
        // Shared block-level safety normalization prevents filter-phase transients
        // exceeding the original peak; it never boosts either side.
        let headroom=usesUltra ? ultraBlockHeadroom(inputPeak:max(sourcePeak[0],sourcePeak[1]),outputPeak:candidatePeak):1
        let leftGain=volume.left*headroom,rightGain=volume.right*headroom
        for i in 0..<left.count{
            left[i]*=leftGain;right[i]*=rightGain
            centerLeft[i]*=leftGain;centerRight[i]*=rightGain
            let ml=left[i]*volume.leftMeter,mr=right[i]*volume.rightMeter
            energy[0]+=Double(ml*ml);energy[1]+=Double(mr*mr);peak[0]=max(peak[0],abs(ml));peak[1]=max(peak[1],abs(mr))
        }
        ultraActivity.record(usesUltra ? ultra.perBand:[(0,0),(0,0),(0,0),(0,0)],frameCount:count,hasSignal:(usesUltra || (widthFactor>4.5 && testFrame==nil && calibrationTime==nil)) && max(sourcePeak[0],sourcePeak[1])>0.0001)
        meters.add(count,energy,peak);sourceMeters.add(count,sourceEnergy,sourcePeak)
        let testID=calibrationTime==nil ? (testFrame?.id ?? 0):0
        if testID != 0{probe.expect(testID,peak[0],peak[1])}
        l.ring.add(left,testID:testID,center:centerLeft);r.ring.add(right,testID:testID,center:centerRight)
    }),"Lectura de audio")
    guard let io else{throw NSError(domain:"No se creó la lectura",code:1)}
    defer{AudioDeviceStop(aid,io);AudioDeviceDestroyIOProcID(aid,io)}
    try control.check()
    try l.start();try r.start()
    try check(AudioDeviceStart(aid,io),"Inicio de captura: comprueba permiso")
    diagnostic.tap("activo")
    status("Estéreo local activo")
    // Local endpoints only. Check HDMI remains present; if unplugged, restore normal audio.
    var lastCheck=ProcessInfo.processInfo.systemUptime,lastDiagnostic=Date.distantPast
    var health=RouteHealth()
    while !control.stopped{
        if control.stopSem.wait(timeout:.now()+0.2) == .success{break}
        if Date().timeIntervalSince(lastDiagnostic)>1{
            diagnostic.queue(0,l.statistics());diagnostic.queue(1,r.statistics());lastDiagnostic=Date()
        }
        if ProcessInfo.processInfo.systemUptime-lastCheck>1.5{
            let presence=scanDevices().presence(left.2,right.2);lastCheck=ProcessInfo.processInfo.systemUptime
            if presence != .present {diagnostic.event("salidas",presence == .missing ? "Ausencia de una salida; comprobando":"Consulta HAL incompleta; comprobando")}
            if let failure=health.observe(presence){throw failure}
        }
    }
}
struct MeterDisplay: Equatable {
    var rms:[Float]=[0,0], peak:[Float]=[0,0], sourceRMS:[Float]=[0,0],sourcePeak:[Float]=[0,0]
    var signalPresent=[false,false]
    var ultraStatus="Ultra · sin dominante"
}
@MainActor final class MeterPresentation:ObservableObject {
    @Published private(set) var value=MeterDisplay()
    func update(_ next:MeterDisplay){if value != next{value=next}}
}
@MainActor final class SoundModel:ObservableObject {
    static let shared=SoundModel()
    @Published var volume:Double
    @Published var macTrim:Double
    @Published var monitorTrim:Double
    @Published var volumeHint="Volumen común"
    @Published var muted=false
    @Published var showCalibration=false
    @Published var calibrating=false
    @Published var calibrationPermissionPending=false
    @Published var calibrationProgress=0.0
    @Published var calibrationMessage=""
    @Published var microphoneName="Detectando micrófono…"
    @Published var microphoneGuide=""
    private var calibrationInputID:AudioDeviceID?
    @Published var calibrationResult:CalibrationRecommendation?
    @Published var testSummary=""
    @Published var testing=false
    @Published var widthMode:StereoWidth
    @Published var exteriorEnabled:Bool
    @Published var centerAmount:Double
    private let center:CenterSetting
    private var fourTesting=false
    @Published var exteriorAvailable=false
    private let exterior:ExteriorSetting
    private var ultraStatus="Ultra · sin dominante"
    let meterPresentation=MeterPresentation()
    @Published var ultraSensitivity:UltraSensitivity
    private let sensitivity:SensitivitySetting
    @Published var exportStatus=""
    private let diagnostic=DiagnosticStore()
    private var lastDiagnosticSnapshot=Date.distantPast
    private let ultraActivity=UltraActivity()
    private let width:WidthSetting
    private var demoStart:Date?
    private let probe=TestProbe()
    private let calibration=CalibrationMeasurement()
    private var inputEngine:AVAudioEngine?
    private var calibrationMapping:ScreenRouting?
    private var calibrationMacTrim:Double=0,calibrationMonitorTrim:Double=0
    private var rms:[Float]=[0,0]
    private var peak:[Float]=[0,0]
    private var sourceRMS:[Float]=[0,0]
    private var sourcePeak:[Float]=[0,0]
    private var signalPresent=[false,false]
    private var quietFrames=[0,0],sourceHold=[0,0],outputHold=[0,0]
    private var lastMeterRefresh=Date.distantPast
    private var lastMicRefresh=Date.distantPast
    private var lastVisibleCheck=Date.distantPast
    private var metersVisible=false
    private func publishMeters(){
        meterPresentation.update(MeterDisplay(rms:rms,peak:peak,sourceRMS:sourceRMS,sourcePeak:sourcePeak,signalPresent:signalPresent,ultraStatus:ultraStatus))
    }
    private let sourceMeters=MeterAccumulator()
    @Published var status="Sin conexión"
    @Published var running=false
    @Published var busy=false
    @Published var reconnecting=false
    @Published var showingError=false
    @Published var mapping:ScreenRouting?
    private let gain=Gain()
    private let tone=TestTone()
    private let meters=MeterAccumulator()
    private var timer:Timer?
    private var screenObserver:NSObjectProtocol?
    private var screenWork:DispatchWorkItem?
    private var control:SessionControl?
    private var activeMapping:ScreenRouting?
    private var quitCompletion:(()->Void)?
    private var started=false, routingWanted=false, pendingRestart=false
    private var layoutError=""
    private var blockedMapping:ScreenRouting?
    private var recovery=RouteRecovery(),lastRecoveryCheck=0.0
    private var recoveryCandidate:ScreenRouting?,recoveryExpected:ScreenRouting?
    private var layoutMisses=0,lastLayoutMiss=0.0
    private var nativeID:AudioDeviceID?
    private var hardware:NativeVolume?
    private var lastVolumeCheck=Date.distantPast
    init(){
        let stored=UserDefaults.standard.object(forKey:"masterVolume") as? Double ?? 0.5
        let initial=max(0,min(1,stored));volume=initial
        let mode:StereoWidth
        if !UserDefaults.standard.bool(forKey:"exteriorNaturalIntroduced"){
            mode = .natural
            UserDefaults.standard.set(true,forKey:"exteriorNaturalIntroduced")
            UserDefaults.standard.set(true,forKey:"ultraModeIntroduced")
            UserDefaults.standard.set(mode.rawValue,forKey:"stereoWidthMode")
        }else if !UserDefaults.standard.bool(forKey:"ultraModeIntroduced"){
            mode = .ultra
            UserDefaults.standard.set(true,forKey:"ultraModeIntroduced")
            UserDefaults.standard.set(mode.rawValue,forKey:"stereoWidthMode")
        }else{mode=StereoWidth(rawValue:UserDefaults.standard.object(forKey:"stereoWidthMode") as? Int ?? 4) ?? .ultra}
        widthMode=mode;width=WidthSetting(mode.factor)
        let outer=UserDefaults.standard.object(forKey:"exteriorEnabled") as? Bool ?? true
        exteriorEnabled=outer;exterior=ExteriorSetting(outer)
        let c=max(0,min(0.5,UserDefaults.standard.object(forKey:"centerAmount") as? Double ?? 0))
        centerAmount=c;center=CenterSetting(Float(c))
        let preset=UltraSensitivity(rawValue:UserDefaults.standard.object(forKey:"ultraSensitivity") as? Int ?? 2) ?? .extreme
        ultraSensitivity=preset;sensitivity=SensitivitySetting(preset)
        macTrim=max(-18,min(0,UserDefaults.standard.object(forKey:"macTrimDB") as? Double ?? 0))
        monitorTrim=max(-18,min(0,UserDefaults.standard.object(forKey:"monitorTrimDB") as? Double ?? 0))
        timer=Timer.scheduledTimer(withTimeInterval:1.0/12.0,repeats:true){[weak self] _ in
            Task{@MainActor in self?.refresh()}
        }
        screenObserver=NotificationCenter.default.addObserver(forName:NSApplication.didChangeScreenParametersNotification,object:nil,queue:.main){[weak self] _ in
            Task{@MainActor in self?.scheduleLayoutUpdate()}
        }
    }
    private func diagnosticConfig()->[String:Any]{
        let route=activeMapping ?? mapping
        func safeName(_ builtIn:Bool,_ name:String)->String{builtIn ? "Altavoces integrados" : "Monitor HDMI/DisplayPort"}
        let left=route.map{safeName($0.leftBuiltIn,$0.leftName)} ?? "Sin asignar"
        let right=route.map{safeName(!$0.leftBuiltIn,$0.rightName)} ?? "Sin asignar"
        var defaultID:AudioDeviceID=0,n:UInt32=4
        var a=AudioObjectPropertyAddress(mSelector:kAudioHardwarePropertyDefaultOutputDevice,mScope:kAudioObjectPropertyScopeGlobal,mElement:kAudioObjectPropertyElementMain)
        _=AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject),&a,0,nil,&n,&defaultID)
        let defaultUID=propString(defaultID,kAudioDevicePropertyDeviceUID)
        let def=route?.leftUID==defaultUID ? left:route?.rightUID==defaultUID ? right:"Otra salida"
        let ultra=ultraActivity.get()
        return ["mode":widthMode.title,"exteriorEnabled":exteriorEnabled,"exteriorAvailable":exteriorAvailable,"centerPercent":Int((centerAmount*100).rounded()),"masterPercent":Int((volume*100).rounded()),"mute":muted,
            "macBookTrimDB":macTrim,"monitorTrimDB":monitorTrim,"left":left,"right":right,"systemDefault":def,
            "systemVolumeDB":hardware.map{Double($0.db) as Any} ?? NSNull(),"state":DiagnosticStore.safe(status),
            "running":running,"busy":busy,"calibrating":calibrating,
            "ultraLeftAttenuationDB":Double(ultra.0),"ultraRightAttenuationDB":Double(ultra.1),"ultraSensitivity":ultraSensitivity.title,"ultraCumulative":ultraActivity.report()]
    }
    private func dbMetric(_ x:Float)->Double{max(-160,Double(20*log10(max(x,0.00000001))))}
    private func captureDiagnosticSnapshot(){
        var values=diagnosticConfig()
        values["inputRMSDBFS"]=sourceRMS.map(dbMetric);values["inputPeakDBFS"]=sourcePeak.map(dbMetric)
        values["outputRMSDBFS"]=rms.map(dbMetric);values["outputPeakDBFS"]=peak.map(dbMetric)
        values["signalPresent"]=signalPresent
        diagnostic.snapshot(values)
    }
    private func diagnosticData()->Data?{
        captureDiagnosticSnapshot()
        let version=Bundle.main.object(forInfoDictionaryKey:"CFBundleShortVersionString") as? String ?? "0.6.5"
        let os=ProcessInfo.processInfo.operatingSystemVersion
        return diagnostic.json(config:diagnosticConfig(),version:version,os:"\(os.majorVersion).\(os.minorVersion).\(os.patchVersion)")
    }
    func exportDiagnostic(){
        guard !calibrating,let data=diagnosticData() else{exportStatus="No se pudo preparar el diagnóstico.";return}
        let panel=NSSavePanel();panel.allowedContentTypes=[.json];panel.canCreateDirectories=true
        panel.directoryURL=FileManager.default.urls(for:.downloadsDirectory,in:.userDomainMask).first
        let date=DiagnosticStore.stamp().replacingOccurrences(of:":",with:"-")
        panel.nameFieldStringValue="Pablo-Sound-diagnostico-\(date).json"
        panel.message="Solo datos técnicos, sin grabaciones ni información personal. Tú decides si lo compartes."
        panel.begin{[weak self] response in
            guard response == .OK,let url=panel.url else{return}
            do {try data.write(to:url,options:.atomic);self?.exportStatus="Diagnóstico guardado."}
            catch {self?.exportStatus="No se pudo guardar el diagnóstico."}
        }
    }
    func copyDiagnostic(){
        guard !calibrating,let data=diagnosticData(),let text=String(data:data,encoding:.utf8) else{exportStatus="No se pudo preparar el diagnóstico.";return}
        NSPasteboard.general.clearContents();NSPasteboard.general.setString(text,forType:.string);exportStatus="Diagnóstico copiado."
    }
    func refresh(){
        let now=Date(),uptime=ProcessInfo.processInfo.systemUptime
        if running{recovery.tickHealthy(uptime)}
        if reconnecting,uptime-lastRecoveryCheck>=1.5{pollRecovery(uptime)}
        let diagnosticDue=now.timeIntervalSince(lastDiagnosticSnapshot)>=2
        if now.timeIntervalSince(lastVisibleCheck)>=0.25{
            lastVisibleCheck=now
            metersVisible=NSApp.windows.contains{$0.title=="Pablo Sound" && $0.isVisible && !$0.isMiniaturized && $0.occlusionState.contains(.visible)}
        }
        if control != nil && Date().timeIntervalSince(lastVolumeCheck)>=0.075 {
            syncVolume()
            if widthMode == .ultra {
                let (l,r)=ultraActivity.get(),a=Int(l.rounded()),b=Int(r.rounded())
                let next=a<2 && b<2 ? "Ultra · sin dominante · ambos activos" :
                    a<2 ? "Domina izquierda · derecha hasta −\(b) dB":
                    b<2 ? "Domina derecha · izquierda hasta −\(a) dB":
                    "Dominio por bandas · I −\(a) dB / D −\(b) dB"
                if ultraStatus != next{ultraStatus=next}
            }
        }
        if showCalibration && !calibrating && now.timeIntervalSince(lastMicRefresh)>=0.5{lastMicRefresh=now;refreshMicName()}
        if calibrating,let t=calibration.elapsed(){calibrationProgress=min(1,t/8.4)
            if defaultMicrophone()?.0 != calibrationInputID{cancelCalibration("Cambió el micrófono. Repite.")}
            else if t>=8.4{finishCalibration()}
            else if (t>=1 && t<2.2)||(t>=6.4 && t<7.6){calibrationMessage="Midiendo altavoz izquierdo…"}
            else if (t>=2.8 && t<4)||(t>=4.6 && t<5.8){calibrationMessage="Midiendo altavoz derecho…"}
            else{calibrationMessage="Midiendo el silencio…"}
        }
        if let began=demoStart,Date().timeIntervalSince(began)>=4{
            demoStart=nil;testing=false
            testSummary=fourTesting ? "Prueba de cuatro terminada. Confirma los cuatro altavoces en orden de izquierda a derecha.":"Comparación terminada: natural primero, ampliado después. El volumen general no se ha elevado."
            fourTesting=false
        }
        if testing,demoStart==nil,let report=probe.resultIfFinished(){
            testing=false
            let l=report["leftSamplesConsumed"] as? Int ?? 0,r=report["rightSamplesConsumed"] as? Int ?? 0
            let left=report["leftEstimatedOutputPeakDBFS"] as? Double,right=report["rightEstimatedOutputPeakDBFS"] as? Double
            if l>0 && r>0{
                testSummary="Prueba correcta: ambas colas de audio han consumido muestras sintéticas. L "+(left.map{String(format:"%.1f",$0)} ?? "−∞")+" · R "+(right.map{String(format:"%.1f",$0)} ?? "−∞")+" dBFS estimados."
            }else{testSummary="Prueba incompleta: no se confirmó señal sintética en "+(l==0 && r==0 ? "las dos salidas":l==0 ? "izquierda":"derecha")+"."}
            // A numeric diagnostic for this synthetic test only. No PCM or private content.
            if let data=try? JSONSerialization.data(withJSONObject:report,options:[.prettyPrinted,.sortedKeys]){
                let dir=FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Pablo Sound Public")
                try? FileManager.default.createDirectory(at:dir,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
                let file=dir.appendingPathComponent("synthetic-test.json")
                try? data.write(to:file,options:.atomic);try? FileManager.default.setAttributes([.posixPermissions:0o600],ofItemAtPath:file.path)
            }
        }
        guard metersVisible || diagnosticDue || testing else{return}
        let elapsed=max(1.0/12.0,min(2,now.timeIntervalSince(lastMeterRefresh)));lastMeterRefresh=now
        let tickCount=max(1,Int((elapsed*18).rounded()))
        let decay=Float(pow(0.79,elapsed*18)),peakDecay=Float(pow(0.85,elapsed*18))
        defer{
            if metersVisible{publishMeters()}
            if diagnosticDue{lastDiagnosticSnapshot=now;captureDiagnosticSnapshot()}
        }
        let s=meters.snapshot(),input=sourceMeters.snapshot()
        guard running,!busy else{
            if rms != [0,0] || peak != [0,0]{rms=[0,0];peak=[0,0]}
            if sourceRMS != [0,0] || sourcePeak != [0,0] || signalPresent != [false,false]{sourceRMS=[0,0];sourcePeak=[0,0];signalPresent=[false,false]}
            return
        }
        for i in 0..<2{
            rms[i]=max(s.0[i],rms[i]*decay);sourceRMS[i]=max(input.0[i],sourceRMS[i]*decay)
            if s.1[i]>=peak[i]{peak[i]=s.1[i];outputHold[i]=9}
            else if outputHold[i]>0{outputHold[i]-=tickCount}else{peak[i]=max(s.1[i],peak[i]*peakDecay)}
            if input.1[i]>=sourcePeak[i]{sourcePeak[i]=input.1[i];sourceHold[i]=9}
            else if sourceHold[i]>0{sourceHold[i]-=tickCount}else{sourcePeak[i]=max(input.1[i],sourcePeak[i]*peakDecay)}
            // Hysteresis: don't label brief musical pauses as a lost channel.
            if input.1[i]>=0.000316{signalPresent[i]=true;quietFrames[i]=0}
            else if input.1[i]<0.0001{quietFrames[i]+=tickCount;if quietFrames[i]>=8{signalPresent[i]=false}}
        }
    }
    private func updateGain(){
        guard let route=activeMapping ?? mapping else{return}
        gain.set(calibratedGain(master:Float(volume),native:hardware,leftBuiltIn:route.leftBuiltIn,macTrim:macTrim,monitorTrim:monitorTrim))
    }
    private func syncVolume(){
        lastVolumeCheck=Date()
        if let nativeID,let state=nativeVolume(nativeID){
            hardware=state
            let next=Double(state.scalar)
            if abs(next-volume)>0.001{
                if calibrating{cancelCalibration("Cambió el volumen. Repite la medición.")}
                volume=next;UserDefaults.standard.set(volume,forKey:"masterVolume")
            }
            if calibrating && state.muted{cancelCalibration("El Mac está silenciado. Repite cuando quieras.")}

            if muted != state.muted{muted=state.muted}
            let hint=state.muted ? "Silencio del Mac activo en las dos salidas":(state.defaultIsBuiltIn ? "Sincronizado con las teclas de volumen del Mac":"Volumen común · usa el deslizador")
            if volumeHint != hint{volumeHint=hint}
        }else if nativeID != nil,hardware != nil{
            // A transient read failure must not unmute HDMI or replace the last known physical gain.
            return
        }else{
            hardware=nil;nativeID=nil;if muted{muted=false};if volumeHint != "Volumen común por software"{volumeHint="Volumen común por software"}
        }
        updateGain()
    }
    private func beginVolume(preserveNative:Bool=false)->Bool{
        nativeID=builtInAudioID()
        hardware=nativeID.flatMap{nativeVolume($0)}
        // During automatic retry we require known physical volume/mute (never guess or raise it).
        guard !preserveNative || hardware != nil else{nativeID=nil;return false}
        // Never increase system volume automatically when starting a session.
        if !preserveNative,let nativeID,let state=hardware,Double(state.scalar)>volume{
            _=writeNativeVolume(nativeID,volume)
        }
        syncVolume();return true
    }
    func setCenter(_ amount:Double){
        if calibrating{cancelCalibration("Cambió el centro. Repite la medición.")}
        centerAmount=max(0,min(0.5,amount));center.set(Float(centerAmount))
        UserDefaults.standard.set(centerAmount,forKey:"centerAmount")
        diagnostic.event("centro","Nivel solicitado: "+String(Int(centerAmount*100))+"%")
    }
    func testFour(){
        guard running,exteriorAvailable,exteriorEnabled,!muted,!calibrating,!testing else{return}
        fourTesting=true;testing=true;demoStart=Date()
        testSummary="Prueba de cuatro: exterior izquierdo, interior izquierdo, interior derecho, exterior derecho."
        tone.startFour()
    }
    func setExterior(_ enabled:Bool){
        guard enabled != exteriorEnabled else{return}
        if calibrating{cancelCalibration("Cambió la colocación acústica. Repite la medición.")}
        exteriorEnabled=enabled;exterior.set(enabled)
        UserDefaults.standard.set(enabled,forKey:"exteriorEnabled")
        diagnostic.event("canales físicos",enabled ? "Altavoces exteriores":"Dispositivos completos")
    }
    func setWidth(_ mode:StereoWidth){
        widthMode=mode;width.set(mode.factor);UserDefaults.standard.set(mode.rawValue,forKey:"stereoWidthMode");diagnostic.event("modo",mode.title)
        if mode == .ultra{ultraActivity.reset()}
    }
    func setSensitivity(_ preset:UltraSensitivity){
        ultraSensitivity=preset;sensitivity.set(preset);UserDefaults.standard.set(preset.rawValue,forKey:"ultraSensitivity")
        ultraActivity.reset();diagnostic.event("sensibilidad Ultra",preset.title)
    }
    func demoWidth(){
        guard running,!muted,!calibrating,!testing else{return}
        testing=true;demoStart=Date();testSummary="Comparando: primero natural, después ampliado…"
        tone.startDemo(widthMode == .natural ? StereoWidth.ultra.factor:widthMode.factor)
    }
    func setVolume(_ value:Double){
        if calibrating{cancelCalibration("Cambió el volumen. Repite la medición.")}
        let next=max(0,min(1,value))
        if let nativeID,hardware != nil,control != nil {
            if writeNativeVolume(nativeID,next){syncVolume();return}
            self.nativeID=nil;hardware=nil;volumeHint="Control por software (volumen físico no disponible)"
        }
        volume=next;UserDefaults.standard.set(volume,forKey:"masterVolume");updateGain()
    }
    func setMacTrim(_ value:Double){
        if calibrating{cancelCalibration("Cambió la calibración. Repite la medición.")}
        macTrim=max(-18,min(0,value));UserDefaults.standard.set(macTrim,forKey:"macTrimDB");updateGain()
    }
    func setMonitorTrim(_ value:Double){
        if calibrating{cancelCalibration("Cambió la calibración. Repite la medición.")}
        monitorTrim=max(-18,min(0,value));UserDefaults.standard.set(monitorTrim,forKey:"monitorTrimDB");updateGain()
    }
    func startIfNeeded(){guard !started else{return};started=true;updateLayout()}
    func scheduleLayoutUpdate(after:Double=0.3){
        screenWork?.cancel()
        let work=DispatchWorkItem{[weak self] in self?.updateLayout()}
        screenWork=work;DispatchQueue.main.asyncAfter(deadline:.now()+after,execute:work)
    }
    private func updateLayout(){
        let scan=scanDevices(),(next,error)=currentRouting(scan:scan)
        // Screen notifications can arrive during an incomplete HAL refresh. Do not stop a live route on one reading.
        if control != nil,next==nil{
            let uptime=ProcessInfo.processInfo.systemUptime
            if layoutMisses==0 || uptime-lastLayoutMiss>=1.2{layoutMisses+=1;lastLayoutMiss=uptime}
            if layoutMisses < (scan.complete ? 2 : 3){scheduleLayoutUpdate(after:1.5);return}
        }else{layoutMisses=0}
        let changed=next != mapping
        mapping=next;layoutError=error
        let outputs=scan.outputs
        let available=next.map{route in
            outputs.first(where:{$0.2==route.leftUID}).map{outputChannelCount($0.0)==2} == true &&
            outputs.first(where:{$0.2==route.rightUID}).map{outputChannelCount($0.0)==2} == true
        } ?? false
        if exteriorAvailable != available{exteriorAvailable=available}
        if changed && !reconnecting{blockedMapping=nil}
        if reconnecting{return}
        guard routingWanted else {
            if control==nil{status=next==nil ? error:"Audio normal · asignación automática lista";showingError=next==nil}
            return
        }
        guard let next else{
            if calibrating{cancelCalibration("Se desconectó una pantalla.")}
            pendingRestart=false;status=error;showingError=true;running=false
            if let control{busy=true;control.stop()}
            return
        }
        if let control{
            if activeMapping != next || control.stopped {
                if calibrating{cancelCalibration("Cambió la disposición de pantallas. Repite la medición.")}
                pendingRestart=true;status="Reasignando canales según las pantallas…";showingError=false;running=false;busy=true;control.stop()
            }
        }else if blockedMapping != next{launch(next)}
    }
    func start(){
        guard !NSWorkspace.shared.runningApplications.contains(where:{["com.pabloapps.mixer","com.pablo.mixer"].contains($0.bundleIdentifier ?? "")}) else{status="Cierra Pablo Mixer antes de activar el estéreo.";return}
        recovery.reset();recoveryExpected=nil;recoveryCandidate=nil;reconnecting=false;busy=false;routingWanted=true;blockedMapping=nil;layoutMisses=0;updateLayout()}
    private func beginRecovery()->Bool{
        guard routingWanted,recovery.begin(ProcessInfo.processInfo.systemUptime) else{return false}
        reconnecting=true;busy=true;running=false;showingError=false;lastRecoveryCheck=0;recoveryCandidate=nil
        status="Audio normal · esperando salidas estables…";diagnostic.event("salidas","Recuperación acotada iniciada")
        return true
    }
    private func pollRecovery(_ now:Double){
        guard routingWanted,control==nil else{return}
        lastRecoveryCheck=now
        let scan=scanDevices(),(next,error)=currentRouting(scan:scan)
        mapping=next;layoutError=error
        if next != recoveryCandidate{recovery.resetStability();recoveryCandidate=next}
        let valid=next.map{route in
            guard scan.presence(route.leftUID,route.rightUID) == .present else{return false}
            if scan.complete{return true}
            guard let expected=recoveryExpected else{return false}
            // An incomplete scan is usable only if the exact previously active devices reappear.
            return Set([route.leftUID,route.rightUID])==Set([expected.leftUID,expected.rightUID])
        } ?? false
        switch recovery.observe(valid:valid,at:now){
        case .retry:
            reconnecting=false
            if let next{blockedMapping=nil;diagnostic.event("salidas","Salidas estables; reintento acotado");launch(next,preserveNative:true)}
        case .expired:
            reconnecting=false;busy=false;showingError=true;blockedMapping=next ?? blockedMapping;recoveryCandidate=nil;recoveryExpected=nil
            routingWanted=false;status="Audio normal activo. Activa estéreo cuando las salidas estén disponibles."
            diagnostic.event("salidas","Recuperación agotada; audio normal")
        case .waiting,.inactive:break
        }
    }
    private func launch(_ routing:ScreenRouting,preserveNative:Bool=false){
        guard control==nil,routingWanted else{return}
        pendingRestart=false;busy=true;running=false;showingError=false;status="Conectando salidas…"
        activeMapping=routing
        guard beginVolume(preserveNative:preserveNative) else{
            activeMapping=nil;blockedMapping=routing
            diagnostic.event("salidas","No se pudo leer el volumen físico; se conserva audio normal")
            if !beginRecovery(){busy=false;showingError=true;routingWanted=false;status="Audio normal activo. Activa estéreo cuando las salidas estén disponibles."}
            return
        }
        let session=SessionControl();control=session;ultraActivity.reset();diagnostic.begin()
        let g=gain,t=tone,m=meters,sm=sourceMeters,cal=calibration,pr=probe,w=width,ua=ultraActivity,sen=sensitivity,outer=exterior,c=center,diag=diagnostic
        DispatchQueue.global(qos:.userInitiated).async{[weak self] in
            do{
                try runAudio(mapping:routing,control:session,gain:g,tone:t,meters:m,sourceMeters:sm,calibration:cal,probe:pr,width:w,ultraActivity:ua,sensitivity:sen,exterior:outer,center:c,diagnostic:diag){state in
                    DispatchQueue.main.async{[weak self] in
                        guard let self, self.control === session,!session.stopped else{return}
                        self.status=state
                        if state=="Estéreo local activo"{self.running=true;self.busy=false;self.recovery.sessionActive(ProcessInfo.processInfo.systemUptime)}
                    }
                }
                DispatchQueue.main.async{[weak self] in self?.finish("Audio normal restaurado",false,session)}
            }catch{
                let e=error as NSError,routeError=error as? RecoverableRouteFailure
                let message=routeError?.message ?? e.domain
                diag.event("error",message,code:e.code)
                DispatchQueue.main.async{[weak self] in self?.finish(session.stopped ? "Audio normal restaurado":message,!session.stopped,session,recoverable:routeError != nil && !session.stopped)}
            }
        }
    }
    private func finish(_ message:String,_ isError:Bool,_ session:SessionControl,recoverable:Bool=false){
        guard control === session else{return}
        diagnostic.event("sesión",message)
        if calibrating || calibrationPermissionPending{cancelCalibration("El estéreo dejó de estar activo.")}
        let previous=activeMapping
        running=false;busy=false;control=nil;activeMapping=nil;nativeID=nil;hardware=nil;muted=false;volumeHint="Volumen común";if testing{probe.cancel();demoStart=nil;testing=false;fourTesting=false;testSummary="Prueba interrumpida."}
        rms=[0,0];peak=[0,0]
        if let reply=quitCompletion{quitCompletion=nil;reply();return}
        if routingWanted,!isError,let next=mapping,pendingRestart || next != previous{pendingRestart=false;launch(next,preserveNative:true);return}
        pendingRestart=false
        // Recover only known route-loss errors (including a confirmed layout disappearance), never permission or DSP/queue errors.
        if routingWanted,(recoverable || (!isError && mapping==nil && previous != nil)){
            blockedMapping=previous;recoveryExpected=previous
            if beginRecovery(){return}
            routingWanted=false;status="Audio normal activo. Activa estéreo cuando las salidas estén disponibles.";showingError=true;return
        }
        if isError {blockedMapping=previous}
        status=message;showingError=isError
    }
    func stop(){
        if calibrating || calibrationPermissionPending{cancelCalibration("Medición detenida.")}
        routingWanted=false;pendingRestart=false;blockedMapping=nil;recovery.reset();recoveryExpected=nil;recoveryCandidate=nil;reconnecting=false;layoutMisses=0;busy=control != nil
        if let control{running=false;busy=true;status="Restaurando audio…";control.stop()}
        else{status="Audio normal restaurado";showingError=false}
    }
    func stopForQuit(_ completion:@escaping()->Void){
        routingWanted=false;pendingRestart=false;recovery.reset();recoveryExpected=nil;recoveryCandidate=nil;reconnecting=false
        if control==nil{completion();return}
        quitCompletion=completion;stop()
    }
    func test(){
        guard running,!calibrating,!muted,!testing else{return}
        testSummary="Reproduciendo prueba izquierda y derecha…";testing=true;tone.start(probe.begin())
    }
    private func defaultMicrophone()->(AudioDeviceID,String,UInt32)?{
        var a=AudioObjectPropertyAddress(mSelector:kAudioHardwarePropertyDefaultInputDevice,mScope:kAudioObjectPropertyScopeGlobal,mElement:kAudioObjectPropertyElementMain)
        var id:AudioDeviceID=0,n:UInt32=4
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject),&a,0,nil,&n,&id)==noErr,id != 0 else{return nil}
        return(id,propString(id,kAudioObjectPropertyName) ?? "Micrófono",transportType(id))
    }
    private func refreshMicName(){
        guard let microphone=defaultMicrophone() else{microphoneName="Sin micrófono";microphoneGuide="Selecciona una entrada en Ajustes del Sistema > Sonido > Entrada.";return}
        let name=microphone.1
        let guide=microphone.2==kAudioDeviceTransportTypeBuiltIn ? "El micrófono integrado está junto al Mac: sesga la medida hacia él. Para mayor precisión, selecciona iPhone (Continuidad) o un micro USB y colócalo a la altura de los oídos.":
            name.lowercased().contains("iphone") ? "Coloca el iPhone donde estén tus oídos. macOS recibe el micrófono mediante Continuidad; Pablo Sound no envía ni guarda audio.":
            "Coloca el micrófono a la altura de los oídos, en el punto de escucha."
        if microphoneName != name{microphoneName=name};if microphoneGuide != guide{microphoneGuide=guide}
    }
    func openCalibration(){
        guard running,!busy,!testing else{return}
        calibrationResult=nil;calibrationMessage="";calibrationProgress=0;refreshMicName();showCalibration=true
    }
    func beginCalibration(){
        guard showCalibration,running,!busy,!calibrating,!calibrationPermissionPending,!muted else{
            calibrationMessage="Activa el estéreo y quita el silencio si deseas medir.";return
        }
        // Only this explicit button can request microphone access.
        switch AVCaptureDevice.authorizationStatus(for:.audio){
        case .authorized:startMicrophone()
        case .notDetermined:
            calibrationPermissionPending=true;calibrationMessage="Esperando permiso del micrófono…"
            AVCaptureDevice.requestAccess(for:.audio){[weak self] granted in
                DispatchQueue.main.async{
                    guard let self,self.calibrationPermissionPending else{return}
                    self.calibrationPermissionPending=false
                    if granted && self.showCalibration && self.running{self.startMicrophone()}
                    else{self.calibrationMessage="No se ha autorizado el micrófono.".description}
                }
            }
        default:calibrationMessage="Permite el micrófono en Ajustes del Sistema > Privacidad y seguridad."
        }
    }
    private func startMicrophone(){
        guard running,showCalibration,let activeMapping else{return}
        // User selects the default microphone in macOS; app does not change it.
        guard let mic=defaultMicrophone(),[kAudioDeviceTransportTypeBuiltIn,kAudioDeviceTransportTypeUSB].contains(mic.2) || mic.1.lowercased().contains("iphone") else{
            calibrationMessage="Selecciona el micrófono integrado, uno USB o el iPhone por Continuidad en Ajustes > Sonido > Entrada.";return
        }
        calibrationInputID=mic.0
        calibrationResult=nil;calibrationProgress=0;calibrationMapping=activeMapping
        calibrationMacTrim=macTrim;calibrationMonitorTrim=monitorTrim
        let engine=AVAudioEngine(),input=engine.inputNode,measurement=calibration
        guard input.outputFormat(forBus:0).channelCount>0 else{calibrationMessage="El micrófono no está disponible.";return}
        input.installTap(onBus:0,bufferSize:1024,format:nil){buffer,_ in measurement.accumulate(buffer)}
        do{
            engine.prepare();try engine.start()
            inputEngine=engine;calibrating=true;calibrationMessage="Midiendo el silencio…";calibration.begin();diagnostic.recordCalibration("medición iniciada")
        }catch{
            input.removeTap(onBus:0);engine.stop();calibrationMessage="No se pudo iniciar el micrófono. Comprueba el permiso."
        }
    }
    private func stopMicrophone(){
        if let engine=inputEngine{engine.inputNode.removeTap(onBus:0);engine.stop();inputEngine=nil}
        calibrating=false;calibrationPermissionPending=false;calibrationInputID=nil
    }
    func cancelCalibration(_ message:String=""){
        let wasMeasuring=calibrating
        calibration.cancel();stopMicrophone();calibrationProgress=0
        if wasMeasuring{diagnostic.recordCalibration("medición cancelada")}
        if !message.isEmpty{calibrationMessage=message}
    }
    private func finishCalibration(){
        let result=calibration.finish();stopMicrophone();calibrationProgress=1
        guard let route=calibrationMapping,route==activeMapping else{calibrationMessage="La disposición cambió. Repite.";return}
        switch recommendCalibration(powers:result.0,counts:result.1,peaks:result.2,leftBuiltIn:route.leftBuiltIn,macTrim:calibrationMacTrim,monitorTrim:calibrationMonitorTrim){
        case .failure(let error):calibrationMessage=error.domain;diagnostic.recordCalibration(error.domain)
        case .success(let recommendation):
            calibrationResult=recommendation;diagnostic.recordCalibration("recomendación",difference:recommendation.difference,remaining:recommendation.remaining)
            calibrationMessage=recommendation.difference<1 ? "La diferencia es inferior a 1 dB: no hace falta corregir." :
                String(format:"El %@ se midió %.1f dB más fuerte en la posición del micrófono.",recommendation.louder,recommendation.difference)
        }
    }
    func acceptCalibration(){
        guard let recommendation=calibrationResult,macTrim==calibrationMacTrim,monitorTrim==calibrationMonitorTrim,
              activeMapping==calibrationMapping else{calibrationResult=nil;calibrationMessage="Cambió un ajuste. Repite la calibración.";return}
        // Acceptance can only attenuate, never increase either output.
        setMacTrim(min(macTrim,recommendation.macTrim));setMonitorTrim(min(monitorTrim,recommendation.monitorTrim));diagnostic.recordCalibration("recomendación aceptada",difference:recommendation.difference,remaining:recommendation.remaining);showCalibration=false
    }
}
final class AppDelegate:NSObject,NSApplicationDelegate {
    func applicationShouldTerminateAfterLastWindowClosed(_ sender:NSApplication)->Bool{false}
    func applicationShouldTerminate(_ sender:NSApplication)->NSApplication.TerminateReply{
        MainActor.assumeIsolated {
            let model=SoundModel.shared
            if !model.running && !model.busy{return .terminateNow}
            model.stopForQuit{sender.reply(toApplicationShouldTerminate:true)}
            return .terminateLater
        }
    }
}
enum MeterSource:String,CaseIterable,Identifiable{
    case output="Salida estimada",input="Entrada original"
    var id:String{rawValue}
    var range:Float{self == .input ? 60:100}
}
func meterFraction(_ value:Float,range:Float)->CGFloat{
    guard value.isFinite,value>0,range>0 else{return 0}
    return CGFloat(max(0,min(1,(20*log10(value)+range)/range)))
}
func meterDB(_ value:Float)->String{
    guard value.isFinite,value>0.00000001 else{return "−∞"}
    return String(format:"%+.0f",20*log10(value))
}
struct VerticalMeter:View{
    let level:Float,peak:Float,range:Float,color:Color
    var body:some View{
        GeometryReader{g in
            let height=g.size.height
            ZStack(alignment:.bottom){
                RoundedRectangle(cornerRadius:5).fill(.quaternary)
                RoundedRectangle(cornerRadius:5).fill(peak>=0.89 ? Color.orange:color)
                    .frame(height:height*meterFraction(level,range:range))
                if meterFraction(peak,range:range)>0{
                    Capsule().fill(.primary).frame(height:2)
                        .offset(y:-max(0,min(height-2,height*meterFraction(peak,range:range))))
                }
            }
        }.accessibilityHidden(true)
    }
}
struct MeterCards:View{
    @ObservedObject var presentation:MeterPresentation
    let mapping:ScreenRouting?
    let outside:Bool
    @AppStorage("meterSource") private var mode:MeterSource = .output
    var levels:[Float]{mode == .input ? presentation.value.sourceRMS:presentation.value.rms}
    var peaks:[Float]{mode == .input ? presentation.value.sourcePeak:presentation.value.peak}
    var ticks:[Int]{mode == .input ? [0,-15,-30,-45,-60]:[0,-25,-50,-75,-100]}
    func name(_ i:Int)->String{
        let raw=i==0 ? mapping?.leftName:mapping?.rightName
        return raw ?? "Sin asignar"
    }
    func label(_ i:Int)->some View{
        VStack(spacing:3){
            Text(i==0 ? (outside ? "EXT. IZQUIERDA · L":"IZQUIERDA · L"):(outside ? "EXT. DERECHA · R":"DERECHA · R")).font(.caption.weight(.bold)).foregroundStyle(i==0 ? Color.blue:Color.purple)
            Text(name(i)).font(.caption.weight(.medium)).lineLimit(1)
            Text(levels[i]>0.00000001 ? meterDB(levels[i])+" dBFS":"Silencio").font(.system(.title3,design:.monospaced).weight(.semibold))
            Text("Pico "+meterDB(peaks[i])+" dBFS").font(.system(.caption2,design:.monospaced)).foregroundStyle(.secondary)
        }.frame(maxWidth:.infinity)
    }
    var content:some View{
        VStack(alignment:.leading,spacing:9){
            HStack{Text("Niveles L / R").font(.headline);Spacer()
                Picker("Señal",selection:$mode){ForEach(MeterSource.allCases){Text($0.rawValue).tag($0)}}.pickerStyle(.segmented).labelsHidden().frame(width:235)
            }
            HStack(alignment:.center,spacing:10){
                GeometryReader{g in
                    ZStack(alignment:.topTrailing){
                        ForEach(ticks,id:\.self){tick in
                            Text(tick == 0 ? "0":String(tick)).font(.system(size:10,design:.monospaced)).foregroundStyle(.secondary)
                                .position(x:g.size.width-14,y:5+(g.size.height-10)*CGFloat(-tick)/CGFloat(mode.range))
                        }
                    }
                }.frame(width:32)
                GeometryReader{g in
                    ZStack{
                        ForEach(ticks,id:\.self){tick in
                            Rectangle().fill(.secondary.opacity(0.20)).frame(height:1)
                                .position(x:g.size.width/2,y:5+(g.size.height-10)*CGFloat(-tick)/CGFloat(mode.range))
                        }
                        HStack(spacing:12){
                            VerticalMeter(level:levels[0],peak:peaks[0],range:mode.range,color:.blue).frame(width:58).frame(width:124)
                            VerticalMeter(level:levels[1],peak:peaks[1],range:mode.range,color:.purple).frame(width:58).frame(width:124)
                        }.frame(width:260).padding(.vertical,5)
                    }
                }
            }.frame(height:126).accessibilityLabel("Escala común de "+String(Int(-mode.range))+" a 0 dBFS")
            HStack(spacing:10){Color.clear.frame(width:32,height:0);HStack{Spacer(minLength:0);HStack(spacing:12){label(0).frame(width:124);label(1).frame(width:124)};Spacer(minLength:0)}}
            Text(mode == .input ? "Señal original, antes del volumen y los efectos.":"Señal estimada tras Ultra, volumen y calibración; no sonoridad acústica.").font(.caption2).foregroundStyle(.secondary)
        }.padding(14).frame(maxWidth:.infinity)
    }
    var body:some View{
        if #available(macOS 26.0,*){content.glassEffect(.regular,in:.rect(cornerRadius:20))}
        else{content.background(.regularMaterial,in:RoundedRectangle(cornerRadius:20))}
    }
}
struct UltraLabel:View{
    @ObservedObject var presentation:MeterPresentation
    var body:some View{Label(presentation.value.ultraStatus,systemImage:"waveform.path").font(.caption.weight(.semibold))}
}
struct SoundView:View{
    @AppStorage("showQuickStart") private var showGuide=true
    @ObservedObject var model:SoundModel
    var cards:some View{MeterCards(presentation:model.meterPresentation,mapping:model.mapping,outside:model.exteriorEnabled && model.exteriorAvailable)}
    var body:some View{
        ScrollView{VStack(alignment:.leading,spacing:16){
            HStack(alignment:.center){
                Image(systemName:"speaker.wave.2.fill").font(.system(size:30,weight:.semibold)).foregroundStyle(.tint)
                VStack(alignment:.leading,spacing:3){Text("Pablo Sound").font(.largeTitle.bold());Text("Estéreo local · según tus pantallas").foregroundStyle(.secondary)}
                Spacer(minLength:0)
            }
            HStack(alignment:.center,spacing:8){
                Circle().fill(model.showingError ? Color.red : model.running ? Color.green : Color.secondary).frame(width:8,height:8)
                Text(model.status).font(.subheadline).lineLimit(2)
                Spacer(minLength:0)
                if model.busy{ProgressView().controlSize(.small)}
            }
            DisclosureGroup("Guía rápida / Quick start",isExpanded:$showGuide){
                VStack(alignment:.leading,spacing:5){
                    Text("1. Conecta una pantalla HDMI o DisplayPort con altavoces a tu Mac y colócala a un lado de la pantalla integrada en Ajustes > Pantallas.")
                    Text("2. Pulsa Activar estéreo; permite el audio del sistema si macOS lo solicita. No se guarda ni envía audio.")
                    Text("3. Prueba L/R a volumen bajo. Usa Natural y ajusta la atenuación a oído. La calibración con micrófono es opcional; Restaurar audio desactiva el enrutamiento.")
                }.font(.caption).foregroundStyle(.secondary).padding(.vertical,4)
            }
            cards
            HStack(spacing:8){
                Toggle("Separar extremos y centro",isOn:Binding(get:{model.exteriorEnabled},set:{model.setExterior($0)})).disabled(!model.exteriorAvailable || model.calibrating || model.testing)
                Spacer();Text(model.exteriorAvailable ? (model.exteriorEnabled ? (model.centerAmount>0 ? "L · C  |  C · R":"L · 0  |  0 · R"):"L · L  |  R · R"):"Salida mono").font(.system(.caption,design:.monospaced)).foregroundStyle(.secondary)
            }
            if model.exteriorAvailable && model.exteriorEnabled{
                HStack(spacing:8){
                    Text("Centro compartido").font(.caption.weight(.semibold))
                    Slider(value:Binding(get:{model.centerAmount},set:{model.setCenter($0)}),in:0...0.5,step:0.05)
                        .accessibilityLabel("Centro compartido").disabled(model.calibrating || model.testing)
                    Text(model.centerAmount==0 ? "Apagado":"\(Int(model.centerAmount*100))%").font(.system(.caption,design:.monospaced)).frame(width:58)
                    Button("Probar 4",action:model.testFour).disabled(!model.running || model.testing || model.calibrating || model.muted)
                }
                Text("Los interiores comparten el audio común con menos volumen; 0% conserva solo los extremos.").font(.caption2).foregroundStyle(.secondary)
            }
            VStack(alignment:.leading,spacing:10){
                HStack{Text("Volumen general").font(.headline);Spacer();Text(model.muted ? "Silencio":"\(Int((model.volume*100).rounded()))%").font(.system(.title2,design:.monospaced).weight(.semibold))}
                HStack(spacing:12){Image(systemName:"speaker.fill").foregroundStyle(.secondary)
                    Slider(value:Binding(get:{model.volume},set:{model.setVolume($0)}),in:0...1).accessibilityLabel("Volumen general")
                    Image(systemName:"speaker.wave.3.fill").foregroundStyle(.secondary)}
                Text(model.volumeHint).font(.caption).foregroundStyle(.secondary)
            }.padding(.vertical,2)
            Divider()
            VStack(alignment:.leading,spacing:8){
                HStack{Text("Amplitud estéreo").font(.headline);Spacer();Button("Comparar",action:model.demoWidth).disabled(!model.running || model.testing)}
                Picker("Amplitud estéreo",selection:Binding(get:{model.widthMode},set:{model.setWidth($0)})){
                    ForEach(StereoWidth.allCases){mode in Text(mode.title).tag(mode)}
                }.pickerStyle(.segmented).labelsHidden()
                if model.widthMode == .ultra{
                    HStack{Text("Sensibilidad").font(.caption.weight(.semibold));Picker("Sensibilidad Ultra",selection:Binding(get:{model.ultraSensitivity},set:{model.setSensitivity($0)})){ForEach(UltraSensitivity.allCases){preset in Text(preset.title).tag(preset)}}.pickerStyle(.segmented).labelsHidden().controlSize(.small)}
                    UltraLabel(presentation:model.meterPresentation)
                    Text("Ultra modifica bandas hasta 24 dB y puede colorear el sonido. Natural conserva el timbre. No separa pistas ni crea estéreo en mono.").font(.caption).foregroundStyle(.secondary)
                }else{Text("Extremo destaca hasta 4× la diferencia lateral al reducir lo común, sin subir el pico ni el volumen. Natural conserva la mezcla original sin filtros; recomendado para evitar sonido acuoso.").font(.caption).foregroundStyle(.secondary)}
            }
            Divider()
            VStack(alignment:.leading,spacing:9){
                HStack{Text("Calibración de altavoces").font(.headline);Spacer();Button("Restablecer"){model.setMacTrim(0);model.setMonitorTrim(0)}.buttonStyle(.borderless).font(.caption)}
                Text("Iguala el volumen a oído: solo atenúa el altavoz que suene más fuerte. Los dB son de la señal, no son presión sonora.").font(.caption).foregroundStyle(.secondary)
                HStack{Text("Mac").frame(width:82,alignment:.leading);Slider(value:Binding(get:{model.macTrim},set:{model.setMacTrim($0)}),in:-18...0,step:0.5);Text(String(format:"%.1f dB",model.macTrim)).font(.system(.caption,design:.monospaced)).frame(width:70,alignment:.trailing)}
                HStack{Text("Monitor").frame(width:82,alignment:.leading);Slider(value:Binding(get:{model.monitorTrim},set:{model.setMonitorTrim($0)}),in:-18...0,step:0.5);Text(String(format:"%.1f dB",model.monitorTrim)).font(.system(.caption,design:.monospaced)).frame(width:70,alignment:.trailing)}
                HStack{Button("Compensar monitor"){model.setMacTrim(model.macTrim-3)}.disabled(model.macTrim<=(-18)).buttonStyle(.borderless);Text("Reduce solo el Mac 3 dB.").font(.caption2).foregroundStyle(.secondary)}
                Button(action:model.openCalibration){Label("Calibrar con micrófono",systemImage:"mic.and.signal.meter")}.disabled(!model.running || model.busy)
            }
            if #available(macOS 26.0,*) {
                HStack{
                    Button(action:model.test){Label("Probar ambos altavoces · L / R",systemImage:"waveform")}.buttonStyle(.glassProminent).tint(.blue).disabled(!model.running || model.testing)
                    Spacer()
                    if model.running || model.busy {Button(action:model.stop){Label("Restaurar audio",systemImage:"stop.circle")}.buttonStyle(.glass).disabled(model.busy && !model.running && !model.reconnecting)}
                    else {Button(action:model.start){Label("Activar estéreo",systemImage:"play.circle")}.buttonStyle(.glassProminent)}
                }
            }else{
                HStack{Button("Probar izquierda y derecha",action:model.test).disabled(!model.running);Spacer();if model.running || model.busy{Button("Restaurar audio",action:model.stop).disabled(model.busy && !model.running && !model.reconnecting)}else{Button("Activar estéreo",action:model.start).buttonStyle(.borderedProminent)}}
            }
            if !model.testSummary.isEmpty{Text(model.testSummary).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)}
            HStack{
                Button(action:model.exportDiagnostic){Label("Exportar diagnóstico",systemImage:"square.and.arrow.up")}.disabled(model.calibrating)
                Button("Copiar JSON",action:model.copyDiagnostic).disabled(model.calibrating)
                Spacer();Text(model.exportStatus).font(.caption2).foregroundStyle(.secondary)
            }
            Text("Los canales se ajustan automáticamente al mover pantallas en Ajustes.").font(.caption).foregroundStyle(.secondary)
        }.padding(26)}.frame(minWidth:560,minHeight:550).onAppear{model.startIfNeeded()}.sheet(isPresented:$model.showCalibration,onDismiss:{model.cancelCalibration()}){CalibrationSheet(model:model)}
    }
}
struct CalibrationSheet:View {
    @ObservedObject var model:SoundModel
    var body:some View {
        VStack(alignment:.leading,spacing:16){
            Label("Calibración recomendada",systemImage:"mic.and.signal.meter").font(.title2.bold())
            Text("El Mac medirá cada altavoz dos veces, en orden alternado, con ruido suave y silencios. Mantén silencio durante unos 8 segundos.").font(.subheadline)
            Label("Entrada seleccionada: "+model.microphoneName,systemImage:"mic.fill").font(.subheadline.weight(.semibold))
            Text(model.microphoneGuide+" Puedes cambiar la entrada en Ajustes del Sistema > Sonido > Entrada.").font(.caption).foregroundStyle(.secondary)
            Text("El resultado es una comparación relativa en la posición del micrófono, no una medición acústica absoluta. No se guarda ni envía audio. No se modifica ningún nivel sin que lo aceptes.").font(.caption).foregroundStyle(.secondary)
            if model.calibrating || model.calibrationPermissionPending{
                ProgressView(value:model.calibrationProgress)
                Text(model.calibrationMessage).font(.subheadline)
            }else if let result=model.calibrationResult{
                Text(model.calibrationMessage).font(.subheadline.weight(.medium))
                if result.changed{
                    Text(String(format:"Recomendación: Mac %.1f dB · monitor %.1f dB",result.macTrim,result.monitorTrim)).font(.headline)
                    if result.remaining>0.9{Text(String(format:"El límite de reducción deja unos %.1f dB de diferencia estimada.",result.remaining)).font(.caption).foregroundStyle(.secondary)}
                }
            }else if !model.calibrationMessage.isEmpty{Text(model.calibrationMessage).font(.subheadline).foregroundStyle(.secondary)}
            HStack{
                Button(model.calibrating ? "Cancelar medición":"Cerrar"){
                    model.cancelCalibration();model.showCalibration=false
                }.keyboardShortcut(.cancelAction)
                Spacer()
                if model.calibrating || model.calibrationPermissionPending{EmptyView()}
                else if model.calibrationResult?.changed == true{Button("Aplicar reducción",action:model.acceptCalibration).buttonStyle(.borderedProminent)}
                else{Button("Iniciar medición",action:model.beginCalibration).buttonStyle(.borderedProminent)}
            }
        }.padding(26).frame(width:480)
    }
}
struct PabloSoundApp:App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate
    private let model=SoundModel.shared
    var body:some Scene{
        WindowGroup("Pablo Sound",id:"sound"){SoundView(model:model)}
            .defaultSize(width:600,height:820).windowResizability(.contentMinSize)
            .commands {
                CommandGroup(after:.help){
                    Button("Guía rápida / Quick start"){UserDefaults.standard.set(true,forKey:"showQuickStart")}
                }
                CommandMenu("Audio"){
                    Button("Aumentar volumen"){model.setVolume(model.volume+0.05)}.keyboardShortcut(.upArrow,modifiers:[.command])
                    Button("Reducir volumen"){model.setVolume(model.volume-0.05)}.keyboardShortcut(.downArrow,modifiers:[.command])
                    Divider()
                    Button("Probar izquierda y derecha",action:model.test).disabled(!model.running)
                    Button("Restaurar audio normal",action:model.stop).disabled(!model.running && !model.busy && !model.reconnecting)
                    Divider();Button("Exportar diagnóstico",action:model.exportDiagnostic).disabled(model.calibrating)
                }
            }
        MenuBarExtra("Pablo Sound",systemImage:"speaker.wave.2"){
            MenuControls(model:model)
        }.menuBarExtraStyle(.window)
    }
}
struct MenuControls:View{
    @ObservedObject var model:SoundModel
    @Environment(\.openWindow) var openWindow
    var body:some View{
        VStack(alignment:.leading,spacing:12){
            Text("Pablo Sound").font(.headline)
            Text(model.status).font(.caption).foregroundStyle(.secondary)
            Slider(value:Binding(get:{model.volume},set:{model.setVolume($0)}),in:0...1)
            Text("Volumen \(Int((model.volume*100).rounded()))%").font(.caption)
            Button("Abrir controles"){openWindow(id:"sound");NSApp.activate(ignoringOtherApps:true)}
            Button("Guía rápida"){UserDefaults.standard.set(true,forKey:"showQuickStart");openWindow(id:"sound");NSApp.activate(ignoringOtherApps:true)}
            Button("Probar izquierda y derecha",action:model.test).disabled(!model.running)
            Button("Restaurar audio normal",action:model.stop).disabled(!model.running && !model.busy && !model.reconnecting)
            Button("Exportar diagnóstico",action:model.exportDiagnostic).disabled(model.calibrating)
            if !model.running && !model.busy{Button("Activar estéreo",action:model.start)}
        }.padding(16).frame(width:252)
    }
}
if CommandLine.arguments.contains("--reconnect-test"){
    let both=DeviceScan(outputs:[(1,"Monitor","L"),(2,"Mac","R")],complete:false)
    let partial=DeviceScan(outputs:[(1,"Monitor","L")],complete:false)
    let absent=DeviceScan(outputs:[(1,"Monitor","L")],complete:true)
    precondition(both.presence("L","R") == .present && partial.presence("L","R") == .unknown && absent.presence("L","R") == .missing)
    var health=RouteHealth()
    precondition(health.observe(.missing)==nil && health.observe(.present)==nil && health.observe(.unknown)==nil && health.observe(.missing)==nil && health.observe(.present)==nil)
    precondition(health.observe(.missing)==nil && health.observe(.missing) == .missing)
    precondition(health.observe(.present)==nil && health.observe(.unknown)==nil && health.observe(.unknown)==nil && health.observe(.unknown) == .enumeration)
    precondition(health.observe(.present)==nil && health.observe(.unknown)==nil && health.observe(.missing)==nil && health.observe(.unknown) == .enumeration)
    var recovery=RouteRecovery()
    precondition(recovery.begin(0) && recovery.observe(valid:true,at:1.5) == .waiting && recovery.observe(valid:false,at:3) == .waiting)
    precondition(recovery.observe(valid:true,at:4.5) == .waiting)
    recovery.resetStability() // a different mapping must start the stability count again
    precondition(recovery.observe(valid:true,at:5.0) == .waiting && recovery.observe(valid:true,at:6.5) == .retry && recovery.attempts==1)
    precondition(recovery.begin(7) && recovery.observe(valid:true,at:8.5) == .waiting && recovery.observe(valid:true,at:10) == .retry && recovery.attempts==2 && !recovery.begin(11))
    recovery.sessionActive(12);recovery.tickHealthy(41);precondition(!recovery.begin(41));recovery.tickHealthy(42);precondition(recovery.begin(43))
    precondition(recovery.observe(valid:true,at:69) == .expired && !recovery.begin(70))
    recovery.reset();precondition(recovery.observe(valid:true,at:71) == .inactive && recovery.attempts==0)
    print("PASS: HAL complete/partial, confirmed absence, mixed failures, stable recovery, bounded attempts/deadline, healthy reset, cancel")
}else if CommandLine.arguments.contains("--diagnostic-test"){
    let d=DiagnosticStore();d.begin();d.event("prueba","/Users/ejemplo/privado")
    for _ in 0..<170{d.event("prueba","evento sintético")}
    for _ in 0..<100{d.snapshot(["masterPercent":30,"inputRMSDBFS":[-12,-18]])}
    d.queue(0,["framesReceived":100,"ringDrops":2,"underrunFrames":3,"nonzeroFramesRead":80])
    d.recordCalibration("sintética",difference:3.2,remaining:0)
    guard let json=d.json(config:["mode":"Ultra","left":"Monitor HDMI externo","right":"Altavoces integrados"],version:"0.6.5",os:"27.3.0"),
        let report=try? JSONSerialization.jsonObject(with:json) as? [String:Any],
        let events=report["recentEvents"] as? [[String:Any]],let snaps=report["recentNumericSnapshots"] as? [[String:Any]] else{fatalError("JSON diagnostic")}
    precondition(events.count<=160 && snaps.count==90 && !(String(data:json,encoding:.utf8) ?? "").contains("/Users/"))
    precondition(DiagnosticStore.safe("/Users/ejemplo/privado")=="Detalle omitido por privacidad")
    print("PASS: bounded JSON diagnostics, privacy redaction, numeric stats")
}else if CommandLine.arguments.contains("--matrix-test"){
    precondition(meterFraction(0,range:100)==0 && meterFraction(1,range:100)==1 && meterFraction(2,range:100)==1)
    precondition(abs(meterFraction(0.01,range:100)-0.6)<0.00001 && abs(meterFraction(0.01,range:60)-(1.0/3))<0.00001)
    precondition(meterFraction(0.001,range:100)<meterFraction(0.01,range:100) && meterDB(0)=="−∞")
    print("PASS: common dBFS scale, vertical comparison and silence")
    let cx=CenterExtractor(rate:48000)
    func centerPeak(_ mode:Int)->Float{
        cx.reset();var peak:Float=0
        for i in 0..<48000{
            let l=Float(sin(2*Double.pi*700*Double(i)/48000))*0.5
            let r:Float=mode==0 ? l:mode==1 ? 0:mode==2 ? -l:Float(sin(2*Double.pi*1700*Double(i)/48000))*0.5
            let c=cx.process(l,r,amount:0.25)
            if i>=40000{peak=max(peak,abs(c))}
        }
        return peak
    }
    let monoC=centerPeak(0),hardC=centerPeak(1),antiC=centerPeak(2),dualC=centerPeak(3)
    precondition(monoC>0.11 && monoC<0.126 && hardC<0.00001 && antiC<0.00001 && dualC<0.001)
    cx.reset()
    var previous:Float=0,maxJump:Float=0
    for i in 0..<48000{
        let c=cx.process(0.5,0.5,amount:i<24000 ? 0.25:0)
        maxJump=max(maxJump,abs(c-previous));previous=c
        precondition(abs(c)<=0.25)
    }
    precondition(maxJump<0.002 && abs(previous)<0.0001)
    let f0=physicalFrame(0.4,outerChannel:0,innerGain:0,center:0.1)
    let f1=physicalFrame(-0.2,outerChannel:1,innerGain:0,center:0.1)
    precondition(f0.0==0.4 && f0.1==0.1 && f1.0==0.1 && f1.1 == -0.2)
    let cr=Ring();cr.add([0.4,-0.2],center:[0.1,0.03])
    let cp=UnsafeMutablePointer<Float>.allocate(capacity:4);defer{cp.deallocate()}
    _ = cr.read(cp,2,0,channels:2,outerChannel:0)
    precondition(Array(UnsafeBufferPointer(start:cp,count:4))==[0.4,0.1,-0.2,0.03])
    let tone4=TestTone()
    for i in 0..<4{
        let t=tone4.four(Int((Double(i)*0.9+0.101)*48000),48000)
        let arr=[t.0,t.1,t.2,t.3]
        precondition(arr.enumerated().allSatisfy{index,value in index==i ? abs(value)>0.001:value==0})
    }
    print(String(format:"PASS: shared center mono %.3f, hard pan %.6f, anti %.6f, independent %.6f; ramp %.6f; exact four-channel route",monoC,hardC,antiC,dualC,maxJump))
    let pl=physicalFrame(0.25,outerChannel:0,innerGain:0),pr=physicalFrame(-0.4,outerChannel:1,innerGain:0)
    precondition(pl.0==0.25 && pl.1==0 && pr.0==0 && pr.1 == -0.4)
    let stereoRing=Ring();stereoRing.add([0.25,-0.4],testID:1)
    let stereoBuffer=UnsafeMutablePointer<Float>.allocate(capacity:4)
    defer{stereoBuffer.deallocate()}
    let stereoStats=stereoRing.read(stereoBuffer,2,1,channels:2,outerChannel:0)
    precondition(stereoStats?.count==2 && Array(UnsafeBufferPointer(start:stereoBuffer,count:4))==[0.25,0,-0.4,0])
    stereoRing.add([0.25,-0.4]);_ = stereoRing.read(stereoBuffer,2,0,channels:2,outerChannel:1)
    precondition(Array(UnsafeBufferPointer(start:stereoBuffer,count:4))==[0,0.25,0,-0.4])
    stereoRing.add([0.25,-0.4]);_ = stereoRing.read(stereoBuffer,2,0,channels:2,outerChannel:1,innerFrom:0,innerTo:1)
    precondition(Array(UnsafeBufferPointer(start:stereoBuffer,count:4))==[0.125,0.25,-0.4,-0.4])
    _ = stereoRing.read(stereoBuffer,2,0,channels:2,outerChannel:1)
    precondition(Array(UnsafeBufferPointer(start:stereoBuffer,count:4))==[0,0,0,0])
    let clean=expandStereo(0.2,-0.4,1);precondition(clean.0==0.2 && clean.1 == -0.4)
    print("PASS: outer L/R PCM routing, inner silence, switch ramp, underrun silence, natural identity")
    let a=routeSample(1,0,1),b=routeSample(0,1,1),c=routeSample(0.3,-0.6,0.5)
    precondition(a.0==1 && a.1==0 && b.0==0 && b.1==1 && c.0==0.15 && c.1 == -0.3)
    let m=MeterAccumulator();m.add(4,[1,4],[0.5,1]);let v=m.snapshot()
    precondition(v.0==[0.5,1] && v.1==[0.5,1] && m.snapshot().0==[0,0])
    let built=CGRect(x:0,y:0,width:1680,height:1050)
    precondition(externalIsLeft(builtIn:built,external:CGRect(x:-1920,y:0,width:1920,height:1080))==true)
    precondition(externalIsLeft(builtIn:built,external:CGRect(x:1680,y:0,width:1920,height:1080))==false)
    precondition(externalIsLeft(builtIn:built,external:CGRect(x:-120,y:1050,width:1920,height:1080))==nil)
    precondition(externalIsLeft(builtIn:built,external:CGRect(x:-1316,y:1050,width:1920,height:1080))==true)
    let native=NativeVolume(scalar:0.5,db:-6,muted:false,defaultIsBuiltIn:true)
    let pair=calibratedGain(master:0.5,native:native,leftBuiltIn:false,macTrim:-6,monitorTrim:0)
    precondition(abs(pair.left-0.8*pow(10,-6.0/20))<0.0001)
    precondition(abs(pair.right-0.8*pow(10,-6.0/20))<0.0001)
    precondition(abs(pair.rightMeter-pow(10,-6.0/20))<0.0001)
    let swapped=calibratedGain(master:0.5,native:native,leftBuiltIn:true,macTrim:-6,monitorTrim:0)
    precondition(swapped.left==pair.right && swapped.right==pair.left && swapped.leftMeter==pair.rightMeter)
    let muted=calibratedGain(master:0.5,native:NativeVolume(scalar:0.5,db:-6,muted:true,defaultIsBuiltIn:true),leftBuiltIn:false,macTrim:-6,monitorTrim:0)
    precondition(muted.left==0 && muted.right==0)
    let counts=[24000,24000,24000,24000,24000],peaks:[Float]=[0.01,0.2,0.1,0.1,0.2]
    let powers=[0.000001,0.004001,0.001001,0.001001,0.004001]
    if case .success(let suggested)=recommendCalibration(powers:powers,counts:counts,peaks:peaks,leftBuiltIn:true,macTrim:-6,monitorTrim:0){
        precondition(abs(suggested.difference-6.02)<0.02 && suggested.macTrim == -12 && suggested.monitorTrim == 0)
    }else{fatalError("estimation")}
    if case .success(let suggested)=recommendCalibration(powers:powers,counts:counts,peaks:peaks,leftBuiltIn:false,macTrim:-6,monitorTrim:-2){
        precondition(suggested.monitorTrim == -8 && suggested.macTrim == -6)
    }else{fatalError("swapped estimation")}
    if case .failure=recommendCalibration(powers:[0.0001,0.0002,0.0003,0.0003,0.0002],counts:counts,peaks:peaks,leftBuiltIn:true,macTrim:0,monitorTrim:0){}else{fatalError("noise rejection")}
    if case .failure=recommendCalibration(powers:powers,counts:counts,peaks:[0.1,0.99,0.1,0.1,0.1],leftBuiltIn:true,macTrim:0,monitorTrim:0){}else{fatalError("clip rejection")}
    if case .failure=recommendCalibration(powers:[0.000001,0.004001,0.001001,0.004001,0.001001],counts:counts,peaks:peaks,leftBuiltIn:true,macTrim:0,monitorTrim:0){}else{fatalError("inconsistent rounds")}
    let synthetic=NativeVolume(scalar:0.25,db:-24,muted:false,defaultIsBuiltIn:true)
    let syntheticGain=calibratedGain(master:0.25,native:synthetic,leftBuiltIn:false,macTrim:-3,monitorTrim:-6)
    let lp=20*log10(0.18*syntheticGain.left*syntheticGain.leftMeter)
    let rp=20*log10(0.18*syntheticGain.right*syntheticGain.rightMeter)
    precondition(lp < -46 && lp > -48 && rp < -43 && rp > -45)
    let ring=Ring();ring.add([0.1,0,-0.05],testID:1)
    let samples=UnsafeMutablePointer<Float>.allocate(capacity:3);let stats=ring.read(samples,3,1);defer{samples.deallocate()}
    precondition(stats?.count==2 && stats?.peak==0.1)
    let mono=expandStereo(0.7,0.7,2.5),anti=expandStereo(0.8,-0.8,2.5),natural=expandStereo(0.3,-0.6,1),isolated=expandStereo(1,0,2.5)
    precondition(abs(mono.0-mono.1)<0.00001 && abs(mono.0-0.28)<0.00001)
    precondition(abs(anti.0-0.8)<0.00001 && abs(anti.1+0.8)<0.00001)
    precondition(abs(natural.0-0.3)<0.00001 && abs(natural.1+0.6)<0.00001)
    precondition(abs(isolated.0-0.7)<0.00001 && abs(isolated.1+0.3)<0.00001)
    for i in -10...10{for j in -10...10{for g:Float in [1,1.8,2.5,4]{
        let x=Float(i)/10,y=Float(j)/10,v=expandStereo(x,y,g)
        precondition(max(abs(v.0),abs(v.1))<=max(abs(x),abs(y))+0.00001)
    }}}
    let clipped=expandStereo(1.7,-1.4,4);precondition(max(abs(clipped.0),abs(clipped.1))<=1)
    let extreme=expandStereo(1,0,4);precondition(abs(extreme.0-0.625)<0.00001 && abs(extreme.1+0.375)<0.00001)
    let extremeMono=expandStereo(1,1,4);precondition(extremeMono.0==0.25 && extremeMono.1==0.25)
    let rate=48000.0
    let u=UltraProcessor(rate:rate)
    var last=u.attenuation,maxStep:Float=0,lop:Float=0,rop:Float=0
    for i in 0..<48000{
        let p=Float(sin(2*Double.pi*1800*Double(i)/rate)*0.5)
        let v=u.process(p*0.8,p*0.2)
        if i>40000{lop=max(lop,abs(v.0));rop=max(rop,abs(v.1))}
        let a=u.attenuation;maxStep=max(maxStep,abs(a.0-last.0),abs(a.1-last.1));last=a
    }
    precondition(u.attenuation.0<0.1 && u.attenuation.1>12 && rop<0.04 && lop>0.35)
    // Alternating dominance follows the real opposite side, with a smooth transition.
    for i in 0..<48000{
        let p=Float(sin(2*Double.pi*1800*Double(i)/rate)*0.5)
        _=u.process(p*0.2,p*0.8);let a=u.attenuation;maxStep=max(maxStep,abs(a.0-last.0),abs(a.1-last.1));last=a
    }
    precondition(u.attenuation.0>12 && u.attenuation.1<1 && maxStep<0.12)
    let monoUltra=UltraProcessor(rate:rate),isolatedUltra=UltraProcessor(rate:rate),dualUltra=UltraProcessor(rate:rate)
    var monoError:Float=0,cross:Float=0,dualL:Float=0,dualR:Float=0
    for i in 0..<24000{
        let a=Float(sin(2*Double.pi*700*Double(i)/rate)*0.4),b=Float(sin(2*Double.pi*1500*Double(i)/rate)*0.4)
        let m=monoUltra.process(a,a);monoError=max(monoError,abs(m.0-a),abs(m.1-a))
        let p=isolatedUltra.process(a,0);cross=max(cross,abs(p.1))
        let d=dualUltra.process(a,b);if i>16000{dualL=max(dualL,abs(d.0));dualR=max(dualR,abs(d.1))}
    }
    precondition(monoError<0.00001 && cross==0 && dualL>0.02 && dualR>0.02)
    precondition(ultraBlockHeadroom(inputPeak:0.4,outputPeak:0.8)==0.5 && ultraBlockHeadroom(inputPeak:0.4,outputPeak:0.2)==1)
    func subtle(_ delta:Float)->(Float,Float){
        let processor=UltraProcessor(rate:rate)
        let weak:Float=pow(10,-delta/20)
        var inPeak:Float=0,outPeak:Float=0
        for i in 0..<24000{
            let p=Float(sin(2*Double.pi*1800*Double(i)/rate)*0.4)
            let v=processor.process(p,p*weak,.extreme)
            if i>=20000{inPeak=max(inPeak,abs(p*weak));outPeak=max(outPeak,abs(v.1))}
        }
        return(processor.attenuation.1,20*log10(max(0.00000001,inPeak)/max(0.00000001,outPeak)))
    }
    let near=subtle(0.1),half=subtle(0.5),one=subtle(1),two=subtle(2)
    precondition(near.0<0.1 && half.0<1 && one.0>3 && two.0>10 && two.1>5)
    let activity=UltraActivity();activity.record([(0,2),(0,4),(1,0),(0,0)],frameCount:100,hasSignal:true)
    activity.record([(0,0),(0,0),(0,0),(0,0)],frameCount:100,hasSignal:true)
    let report=activity.report()
    precondition(report["activationPercent"] as? Double == 50 && report["maxAttenuationDB"] as? Double == 4 && report["averageAttenuationDB"] as? Double == 2)
    print(String(format:"Sensitivity PASS: 0.1dB → %.2f; 0.5 → %.2f; 1 → %.2f; 2 → %.2f dB max reduction; 2dB actual weak peak reduction %.2f",near.0,half.0,one.0,two.0,two.1))
    print(String(format:"Ultra PASS: 80/20 weak peak %.3f vs dominant %.3f; max gain step %.3f dB; mono error %.8f; cross-feed %.9f",rop,lop,maxStep,monoError,cross))
    print("PASS: Ultra dominance, mono, hard-pan, dual simultaneous, transition/headroom; stereo width, original L/R, geometry, RMS, master dB, trim, mute, synthetic mic and telemetry")
    print(String(format:"At synthetic 25%% master and trims, synthetic peaks L %.1f, R %.1f dBFS",lp,rp))
}else{
    PabloSoundApp.main()
}
