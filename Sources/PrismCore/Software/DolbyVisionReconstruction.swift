import Foundation
import CoreMedia
import CoreVideo
import Metal
import VideoToolbox
import Libavcodec
import Libavutil

/// Experimental in-band Profile 7 composition. The decoder owns the instance
/// (one serial feed queue). The output is BT.2020/PQ, not a DV bitstream.
/// Implements inverse mapping and LINEAR_DZ residuals; not Dolby display trims.
final class DolbyVisionReconstruction {
    static let marker = "PrismCore.DolbyVisionReconstructed" as CFString
    private let queue: MTLCommandQueue
    private let kernel: MTLComputePipelineState
    private var cache: CVMetalTextureCache?
    private var pool: CVPixelBufferPool?
    private var width = 0, height = 0
    private let lengthSize: Int
    private let enhancement: SoftwareVideoDecoder
    private var enhancementFrames: [(CMTime, CVPixelBuffer)] = []
    private var failedEL = false
    private var didDrainEL = false
    private var loggedFailure = false
    private var loggedSuccess = false
    private var measurementCount = 0
    private var totalMetalMilliseconds = 0.0
    private var totalGPUMilliseconds = 0.0
    private var gpuMeasurementCount = 0

    init?(codecpar: UnsafePointer<AVCodecParameters>, timeBase: AVRational,
          averageFrameRate: AVRational) {
        guard VTIsHardwareDecodeSupported(kCMVideoCodecType_HEVC),
              let extra = codecpar.pointee.extradata,
              codecpar.pointee.extradata_size > 0,
              let n = HEVCNALUnits.lengthSize(fromHVCC: Data(bytes: extra, count: Int(codecpar.pointee.extradata_size))),
              let device = MTLCreateSystemDefaultDevice(),
              let queue = device.makeCommandQueue(),
              let library = try? device.makeLibrary(source: Self.shader, options: nil),
              let function = library.makeFunction(name: "composeDV"),
              let kernel = try? device.makeComputePipelineState(function: function),
              let params = avcodec_parameters_alloc() else { return nil }
        var owned: UnsafeMutablePointer<AVCodecParameters>? = params
        defer { avcodec_parameters_free(&owned) }
        params.pointee.codec_type = AVMEDIA_TYPE_VIDEO
        params.pointee.codec_id = AV_CODEC_ID_HEVC
        // EL has its own VPS/SPS/PPS in the wrapped NAL units. Do not copy BL hvcC.
        guard let decoder = try? SoftwareVideoDecoder(codecpar: params,
            timeBase: timeBase, averageFrameRate: averageFrameRate,
            allowHardware: true, requireHardware: true) else { return nil }
        self.queue = queue
        self.kernel = kernel
        self.lengthSize = n
        self.enhancement = decoder
        guard CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, device, nil, &cache) == kCVReturnSuccess else { return nil }
    }

    /// The inner NAL (including its HEVC header) is a normal HEVC NAL.
    /// Never send BL parameter sets to the EL decoder.
    static func enhancementAnnexB(_ bytes: UnsafeBufferPointer<UInt8>, lengthSize: Int) -> Data? {
        guard let units = HEVCNALUnits.units(in: bytes, lengthSize: lengthSize) else { return nil }
        var result = Data()
        for unit in units where unit.type == 63 {
            guard unit.bytes.count >= 4 else { return nil }
            result.append(contentsOf: [0, 0, 0, 1])
            result.append(contentsOf: unit.bytes.dropFirst(2))
        }
        return result
    }

    func feed(_ packet: UnsafeMutablePointer<AVPacket>?) {
        guard !failedEL, !didDrainEL else { return }
        do {
            if let packet {
                guard let bytes = packet.pointee.data, packet.pointee.size > 0,
                      let payload = Self.enhancementAnnexB(
                        UnsafeBufferPointer(start: bytes, count: Int(packet.pointee.size)), lengthSize: lengthSize),
                      !payload.isEmpty else { return }
                guard let copy = av_packet_alloc() else { return }
                var owned: UnsafeMutablePointer<AVPacket>? = copy
                defer { av_packet_free(&owned) }
                try FFmpegError.check(av_new_packet(copy, Int32(payload.count)), "EL packet")
                guard let destination = copy.pointee.data else { return }
                payload.copyBytes(to: destination, count: payload.count)
                copy.pointee.pts = packet.pointee.pts
                copy.pointee.dts = packet.pointee.dts
                copy.pointee.duration = packet.pointee.duration
                copy.pointee.flags = packet.pointee.flags
                try enhancement.decode(copy, emit: accept)
            } else {
                didDrainEL = true
                try enhancement.decode(nil, emit: accept)
            }
        } catch {
            failedEL = true
            enhancementFrames.removeAll()
            enhancement.close()
            NSLog("[PrismCore][DV] EL VideoToolbox decoder unavailable; no CPU fallback: %@", String(describing: error))
        }
    }

    private func accept(_ sample: CMSampleBuffer) {
        let pts = CMSampleBufferGetPresentationTimeStamp(sample)
        guard pts.isValid, let image = CMSampleBufferGetImageBuffer(sample) else { return }
        enhancementFrames.append((pts, image))
        if enhancementFrames.count > 16 { enhancementFrames.removeFirst() }
    }

    func flush() {
        enhancement.flushBuffers()
        enhancementFrames.removeAll()
        // A hardware failure is latched for this session; seeking must not
        // retry an unavailable second hardware decoder or fall back to CPU.
        didDrainEL = false
    }

    private func array<T, E>(_ tuple: T, _: E.Type) -> [E] {
        withUnsafeBytes(of: tuple) { Array($0.bindMemory(to: E.self)) }
    }

    /// Flatten only FFmpeg's parsed, frame-local RPU. Do not interpret raw data
    /// offsets ourselves. Layout is a Float array shared with the Metal kernel.
    private func parameters(_ frame: UnsafeMutablePointer<AVFrame>) -> ([Float], Bool)? {
        guard let sd = av_frame_get_side_data(frame, AV_FRAME_DATA_DOVI_METADATA),
              let bytes = sd.pointee.data,
              sd.pointee.size >= MemoryLayout<AVDOVIMetadata>.size else { return nil }
        let m = UnsafeRawPointer(bytes).assumingMemoryBound(to: AVDOVIMetadata.self)
        guard let h = av_dovi_get_header(m), let d = av_dovi_get_mapping(m),
              let c = av_dovi_get_color(m) else { return nil }
        let header = h.pointee, mapping = d.pointee, color = c.pointee
        guard header.bl_bit_depth == 10, header.el_bit_depth == 10,
              header.coef_log2_denom <= 32 else { return nil }
        let denominator = Float(pow(2.0, Double(header.coef_log2_denom)))
        let curves = [mapping.curves.0, mapping.curves.1, mapping.curves.2]
        let nlq = [mapping.nlq.0, mapping.nlq.1, mapping.nlq.2]
        // Each component: count, pivots[9], eight segments of 24 floats,
        // followed by four NLQ values. Matrix/vector section follows.
        var out = [Float](repeating: 0, count: 641)
        for i in 0..<3 {
            let curve = curves[i], b = i * 206
            let count = Int(curve.num_pivots)
            guard (2...9).contains(count) else { return nil }
            out[b] = Float(count)
            let pivots = array(curve.pivots, UInt16.self)
            for k in 0..<count { out[b+1+k] = Float(pivots[k]) / 1024 }
            let methods = array(curve.mapping_idc, AVDOVIMappingMethod.self)
            let poly = array(curve.poly_coef, Int64.self)
            let po = array(curve.poly_order, UInt8.self)
            let mmr = array(curve.mmr_coef, Int64.self)
            let mo = array(curve.mmr_order, UInt8.self)
            let mc = array(curve.mmr_constant, Int64.self)
            for k in 0..<(count-1) {
                let t = b+10+k*24
                if methods[k] == AV_DOVI_MAPPING_POLYNOMIAL {
                    guard po[k] <= 2 else { return nil }
                    for j in 0...Int(po[k]) { out[t+1+j] = Float(poly[k*3+j])/denominator }
                } else if methods[k] == AV_DOVI_MAPPING_MMR {
                    let order = Int(mo[k])
                    guard (1...3).contains(order) else { return nil }
                    out[t] = Float(order)
                    out[t+1] = Float(mc[k])/denominator
                    for j in 0..<(order*7) { out[t+2+j] = Float(mmr[k*21+j])/denominator }
                } else { return nil }
            }
            let q = nlq[i]
            out[b+202] = Float(q.nlq_offset)
            out[b+203] = Float(q.linear_deadzone_slope)/denominator
            out[b+204] = Float(q.linear_deadzone_threshold)/denominator
            out[b+205] = Float(q.vdr_in_max)/denominator
        }
        let needsEL = header.disable_residual_flag == 0 &&
            nlq.contains { $0.linear_deadzone_slope != 0 || $0.linear_deadzone_threshold != 0 || $0.nlq_offset != 0 }
        if needsEL {
            guard mapping.nlq_method_idc == AV_DOVI_NLQ_LINEAR_DZ else { return nil }
        }
        func rational(_ r: AVRational) -> Float { r.den == 0 ? .nan : Float(r.num)/Float(r.den) }
        for (i, v) in array(color.ycc_to_rgb_matrix, AVRational.self).enumerated() { out[618+i] = rational(v) }
        for (i, v) in array(color.ycc_to_rgb_offset, AVRational.self).enumerated() { out[627+i] = rational(v) }
        for (i, v) in array(color.rgb_to_lms_matrix, AVRational.self).enumerated() { out[630+i] = rational(v) }
        out[639] = needsEL ? 1 : 0
        guard out.allSatisfy({ $0.isFinite }) else { return nil }
        return (out, needsEL)
    }

    func reconstruct(_ base: CVPixelBuffer, frame: UnsafeMutablePointer<AVFrame>,
                     pts: CMTime) -> CVPixelBuffer? {
        guard let (params, needsEL) = parameters(frame) else {
            if !loggedFailure {
                NSLog("[PrismCore][DV] RPU mapping unavailable; keeping HDR10 base")
                loggedFailure = true
            }
            return nil
        }
        guard pts.isValid else { return nil }
        // Pair by presentation timestamp, never by decode order or nearest
        // frame. Missing or unmatched residual -> original BL (not DV).
        let matched = enhancementFrames.first(where: { CMTimeCompare($0.0, pts) == 0 })?.1
        enhancementFrames.removeAll { CMTimeCompare($0.0, pts) <= 0 }
        guard !needsEL || matched != nil else {
            if !loggedFailure {
                NSLog("[PrismCore][DV] Missing matching FEL frame; keeping HDR10 base")
                loggedFailure = true
            }
            return nil
        }
        let el = matched ?? base
        guard let result = render(base: base, el: el, parameters: params) else { return nil }
        if !loggedSuccess {
            NSLog("[PrismCore][DV] Reconstructed %@ into BT.2020/PQ via VideoToolbox surfaces + Metal", needsEL ? "BL+FEL" : "BL+RPU")
            loggedSuccess = true
        }
        return result
    }

    private func textures(_ image: CVPixelBuffer, writable: Bool = false) -> (CVMetalTexture, CVMetalTexture)? {
        let format = CVPixelBufferGetPixelFormatType(image)
        guard format == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange ||
              format == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange,
              CVPixelBufferGetPlaneCount(image) == 2, let cache else { return nil }
        var y: CVMetalTexture?, uv: CVMetalTexture?
        let attributes = [kCVMetalTextureUsage: (writable ? MTLTextureUsage.shaderWrite : MTLTextureUsage.shaderRead).rawValue] as CFDictionary
        guard CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, cache, image, attributes,
            .r16Unorm, CVPixelBufferGetWidthOfPlane(image, 0), CVPixelBufferGetHeightOfPlane(image, 0), 0, &y) == kCVReturnSuccess,
              CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, cache, image, attributes,
            .rg16Unorm, CVPixelBufferGetWidthOfPlane(image, 1), CVPixelBufferGetHeightOfPlane(image, 1), 1, &uv) == kCVReturnSuccess,
              let y, let uv else { return nil }
        return (y, uv)
    }

    private func render(base: CVPixelBuffer, el: CVPixelBuffer, parameters: [Float]) -> CVPixelBuffer? {
        let w = CVPixelBufferGetWidth(base), h = CVPixelBufferGetHeight(base)
        guard w > 0, h > 0, w % 2 == 0, h % 2 == 0 else { return nil }
        if pool == nil || width != w || height != h {
            pool = nil
            let attributes: [CFString: Any] = [
                kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
                kCVPixelBufferWidthKey: w, kCVPixelBufferHeightKey: h,
                kCVPixelBufferMetalCompatibilityKey: true,
                kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary
            ]
            guard CVPixelBufferPoolCreate(kCFAllocatorDefault, nil, attributes as CFDictionary, &pool) == kCVReturnSuccess else { return nil }
            width = w; height = h
        }
        guard let pool else { return nil }
        var output: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &output) == kCVReturnSuccess,
              let output, let a = textures(base), let b = textures(el), let o = textures(output, writable: true),
              let command = queue.makeCommandBuffer(), let encoder = command.makeComputeCommandEncoder() else { return nil }
        let refs = [a.0, a.1, b.0, b.1, o.0, o.1]
        for (index, ref) in refs.enumerated() {
            encoder.setTexture(CVMetalTextureGetTexture(ref), index: index)
        }
        parameters.withUnsafeBytes { bytes in
            if let address = bytes.baseAddress {
                encoder.setBytes(address, length: bytes.count, index: 0)
            }
        }
        encoder.setComputePipelineState(kernel)
        encoder.dispatchThreads(MTLSize(width: w/2, height: h/2, depth: 1),
            threadsPerThreadgroup: MTLSize(width: 8, height: 8, depth: 1))
        encoder.endEncoding()
        let submittedAt = ProcessInfo.processInfo.systemUptime
        command.commit()
        // The output belongs to the sample renderer immediately after return.
        // Keep IOSurfaces and texture references alive until writes complete.
        command.waitUntilCompleted()
        withExtendedLifetime(refs) {}
        guard command.status == .completed else { return nil }
        measurementCount += 1
        totalMetalMilliseconds += (ProcessInfo.processInfo.systemUptime - submittedAt) * 1000
        if command.gpuEndTime > command.gpuStartTime, command.gpuStartTime > 0 {
            gpuMeasurementCount += 1
            totalGPUMilliseconds += (command.gpuEndTime - command.gpuStartTime) * 1000
        }
        if measurementCount == 120 {
            let gpu = gpuMeasurementCount > 0 ? totalGPUMilliseconds / Double(gpuMeasurementCount) : -1
            NSLog("[PrismCore][DV] Metal avg %.2f ms (GPU %.2f ms, -1 unavailable), %dx%d", totalMetalMilliseconds / Double(measurementCount), gpu, w, h)
            measurementCount = 0; totalMetalMilliseconds = 0
            gpuMeasurementCount = 0; totalGPUMilliseconds = 0
        }
        CVBufferSetAttachment(output, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_2020, .shouldPropagate)
        CVBufferSetAttachment(output, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_2020, .shouldPropagate)
        CVBufferSetAttachment(output, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ, .shouldPropagate)
        CVBufferSetAttachment(output, Self.marker, kCFBooleanTrue, .shouldNotPropagate)
        return output
    }

    // ST 2084; 1.0 linear corresponds to 10,000 cd/m².
    // Dolby inverse mapping and NLQ math use normalized code values, not nits.
    private static let shader = """
    #include <metal_stdlib>
    using namespace metal;
    float3 pqDecode(float3 x) {
        float3 v = pow(clamp(x,0.0f,1.0f),float3(32.0f/2523.0f));
        return pow(max(v-3424.0f/4096.0f,0.0f)/max(2413.0f/128.0f-2392.0f/128.0f*v,1e-6f),float3(16384.0f/2610.0f));
    }
    float3 pqEncode(float3 x) {
        float3 v = pow(clamp(x,0.0f,1.0f),float3(2610.0f/16384.0f));
        return pow((3424.0f/4096.0f+2413.0f/128.0f*v)/(1.0f+2392.0f/128.0f*v),float3(2523.0f/32.0f));
    }
    float3 matMul(constant float* m, float3 x) {
        return float3(dot(float3(m[0],m[1],m[2]),x), dot(float3(m[3],m[4],m[5]),x), dot(float3(m[6],m[7],m[8]),x));
    }
    float reshape(constant float* c, float3 s, uint i) {
        int count=int(c[0]), k=0;
        while(k<count-2 && s[i]>=c[2+k]) ++k;
        constant float* q=c+10+k*24;
        float v=s[i];
        if(q[0]==0) return clamp(q[1]+v*(q[2]+v*q[3]),0.0f,1.0f);
        float terms[7]={s.x,s.y,s.z,s.x*s.y,s.x*s.z,s.y*s.z,s.x*s.y*s.z};
        float result=q[1];
        for(int j=0;j<7;++j) {
            float t=terms[j], n=t;
            for(int order=0;order<int(q[0]);++order) { result+=n*q[2+order*7+j]; n*=t; }
        }
        return clamp(result,0.0f,1.0f);
    }
    float3 sampleCodes(texture2d<float,access::sample> y, texture2d<float,access::sample> uv, float2 p) {
        constexpr sampler s(coord::normalized, address::clamp_to_edge, filter::linear);
        return float3(y.sample(s,p).r,uv.sample(s,p).rg) * (65535.0f/64.0f);
    }
    float3 convertDV(float3 base, float3 el, constant float* p) {
        float3 clamped=base/1024.0f;
        for(uint i=0;i<3;i++){ constant float* c=p+i*206; clamped[i]=clamp(clamped[i],c[1],c[int(c[0])]); }
        float3 signal;
        for(uint i=0;i<3;i++){
            constant float* c=p+i*206;
            float v=reshape(c,clamped,i);
            if(p[639]>0.5f){
                float r=round(el[i]-c[202]);
                float residual=sign(r)*((abs(r)-0.5f)*c[203]+c[204]);
                v+=clamp(residual,-c[205],c[205]);
            }
            signal[i]=clamp(v,0.0f,1.0f);
        }
        float3 nonlinear=matMul(p+618,signal-float3(p[627],p[628],p[629]));
        float3 lms=matMul(p+630,pqDecode(nonlinear));
        float3 rgb=float3(dot(float3(3.06439677,-2.16596123,0.10155741),lms),
                          dot(float3(-0.65613131,1.78556941,-0.12943951),lms),
                          dot(float3(0.01736063,-0.04724453,1.02988947),lms));
        rgb=pqEncode(rgb);
        float y=dot(rgb,float3(0.2627,0.6780,0.0593));
        return float3(y,(rgb.b-y)/1.8814,(rgb.r-y)/1.4746);
    }
    kernel void composeDV(texture2d<float,access::sample> by [[texture(0)]],
      texture2d<float,access::sample> bc [[texture(1)]],
      texture2d<float,access::sample> ey [[texture(2)]],
      texture2d<float,access::sample> ec [[texture(3)]],
      texture2d<float,access::write> oy [[texture(4)]],
      texture2d<float,access::write> oc [[texture(5)]],
      constant float* p [[buffer(0)]], uint2 gid [[thread_position_in_grid]]) {
        if(any(gid>=uint2(oc.get_width(),oc.get_height()))) return;
        float2 size=float2(oy.get_width(),oy.get_height());
        float2 chroma=float2(0);
        for(uint j=0;j<2;j++) for(uint i=0;i<2;i++){
            uint2 pos=gid*2+uint2(i,j);
            float2 uv=(float2(pos)+0.5f)/size;
            float3 v=convertDV(sampleCodes(by,bc,uv),sampleCodes(ey,ec,uv),p);
            oy.write(float4(round(clamp(64.0f+876.0f*v.x,64.0f,940.0f))*(64.0f/65535.0f)),pos);
            chroma+=v.yz*0.25f;
        }
        oc.write(float4(round(clamp(512.0f+896.0f*chroma,64.0f,960.0f))*(64.0f/65535.0f),0,1),gid);
    }
    """
}
