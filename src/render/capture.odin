package render

import stbi "vendor:stb/image"
import vk "vendor:vulkan"
import "core:path/filepath"
import "core:time"
import "core:mem"
import "core:fmt"
import "core:log"
import "core:strings"
import "core:os"
import "base:runtime"

CAPTURE_DIR :: #config(CAPTURE_DIR, ".")
NUM_CHANNELS :: 4
g_ffmpeg_quality: i32 = 20

PendingCapture :: struct {
    extent:      [2]u32,
    screenshot:  bool,
    video_frame: bool,
}

Recorder :: struct {
    process:              os.Process,
    pipe:                 ^os.File,
    framerate:            i32,
    recording:            bool,
    screenshot_requested: bool,
    capture_buffers:      []Buffer,
    pending_captures:     []PendingCapture
}

recorder_initialize :: proc(renderer: ^Renderer, recorder: ^Recorder) {
    recorder^ = {
        recording = false,
        screenshot_requested = false,
        framerate = renderer.window.glfw_mode.refresh_rate, // By default
    }
    recorder.capture_buffers = make([]Buffer, renderer.frames_in_flight)
    recorder.pending_captures = make([]PendingCapture, renderer.frames_in_flight)
    buffer_size := image_get_size(renderer.draw_image)
    for &buffer in recorder.capture_buffers {
        buffer = buffer_create(renderer, buffer_size, 1, { .TRANSFER_DST }, .CPU_READ)
    }
}

recorder_destroy :: proc(renderer: ^Renderer, recorder: ^Recorder) {
    for &buffer in recorder.capture_buffers {
        buffer_destroy(renderer, &buffer)
    }
    delete(recorder.capture_buffers)
    delete(recorder.pending_captures)
    recorder^ = {}
}

recorder_resize_buffers :: proc(renderer: ^Renderer, recorder: ^Recorder) {
    new_size := image_get_size(renderer.draw_image)
    for &buffer, i in recorder.capture_buffers {
        buffer_destroy(renderer, &buffer)
        buffer = buffer_create(renderer, new_size, 1, { .TRANSFER_DST }, .CPU_READ)
    }
}

@(private)
capture_get_output_filename :: proc(filename: string, extension: string, allocator: runtime.Allocator) -> string {
    right_now := time.now()
    hour, min, sec, nanos := time.precise_clock_from_time(right_now)
    year, month, day := time.date(right_now)
    return fmt.aprintf("%s-%d-%2d-%2d_%2d:%2d:%2d:%9d%s", filename, year, month, day, hour, min, sec, nanos, extension, allocator=allocator)
}

capture_request_screenshot :: proc(renderer: ^Renderer) {
    renderer.recorder.screenshot_requested = true
}

@(private="file")
capture_screenshot :: proc(renderer: ^Renderer, extent: [2]u32) {
    capture_buffer := &renderer.recorder.capture_buffers[renderer.frame_index]

    filename             := capture_get_output_filename("screenshot", ".png", context.temp_allocator)
    complete_filepath, _ := filepath.join({CAPTURE_DIR, filename}, context.temp_allocator)
    complete_filepath_c  := strings.clone_to_cstring(complete_filepath, context.temp_allocator)

    stbi.write_png(complete_filepath_c, i32(extent.x), i32(extent.y), NUM_CHANNELS, capture_buffer.data_ptr, 0)
    log.infof("Saved screenshot: %s", filename)

    free_all(context.temp_allocator)
}

@(private="file")
capture_copy_image :: proc(cmd: vk.CommandBuffer, renderer: ^Renderer) {
    recorder := &renderer.recorder
    if !recorder.screenshot_requested && !recorder.recording do return

    draw_image := &renderer.draw_image
    capture_buffer := recorder.capture_buffers[renderer.frame_index]

    // Copy the draw image to the capture_buffer buffer
    copy_info := vk.BufferImageCopy{
        bufferOffset        = 0,
        bufferRowLength     = 0,
        bufferImageHeight   = 0,
        imageExtent         = renderer.draw_extent,
        imageSubresource    = {
            aspectMask  = draw_image.aspect_flags,
            mipLevel    = 0,
            layerCount  = 1,
        },
    }
    vk.CmdCopyImageToBuffer(cmd, draw_image.handle, draw_image.layout, capture_buffer.handle, 1, &copy_info)

    recorder.pending_captures[renderer.frame_index] = {
        extent      = { renderer.draw_extent.width, renderer.draw_extent.height },
        screenshot  = recorder.screenshot_requested,
        video_frame = recorder.recording
    }

    renderer.recorder.screenshot_requested = false
}

// Initialize the ffmpeg process
capture_start_recording :: proc(renderer: ^Renderer) {
    if renderer.recorder.recording do return

    recorder := &renderer.recorder
    resolution := fmt.aprintf("%dx%d", renderer.draw_extent.width, renderer.draw_extent.height, allocator=context.temp_allocator)
    framerate  := fmt.aprintf("%d", recorder.framerate, allocator=context.temp_allocator)
    quality    := fmt.aprintf("%d", g_ffmpeg_quality, allocator=context.temp_allocator)

    filename := capture_get_output_filename("recording", ".mp4", context.temp_allocator)

    args := []string {
        "ffmpeg",
        "-loglevel", "info",
        "-y",

        "-f", "rawvideo",
        "-pix_fmt", "rgba",
        "-s", resolution,
        "-r", framerate,
        "-i", "-",

        "-c:v", "libx264",
        // "-preset", "fast",
        "-crf", quality, // Quality level

        // "-vf", "scale=out_color_matrix=bt709:out_range=tv",
        "-vf", "crop=trunc(iw/2)*2:trunc(ih/2)*2,scale=out_color_matrix=bt709:out_range=tv",

        "-pix_fmt", "yuv420p",
        "-colorspace", "bt709", "-color_primaries", "bt709",
        "-color_trc", "bt709", "-color_range", "tv",
        "-movflags", "+faststart",
        filename,
    }

    read_end, write_end, pipe_err := os.pipe()
    if pipe_err != nil {
        log.error("Failed to create pipes: %v!", pipe_err)
        return
    }

    process, process_err := os.process_start(os.Process_Desc{
        working_dir = CAPTURE_DIR,
        command     = args,
        stdin       = read_end,
        stdout      = os.stdout,
        stderr      = os.stderr,
    })
    if process_err != nil {
        log.errorf("Failed to start ffmpeg process: %v!", process_err)
        os.close(read_end)
        os.close(write_end)
        return
    }

    os.close(read_end) // Need to close the read end or else we will wait on process forever
    recorder.process   = process
    recorder.pipe      = write_end
    renderer.recorder.recording = true

    log.infof("Began recording: %s", filename)
    free_all(context.temp_allocator)
}

capture_end_recording :: proc(renderer: ^Renderer) {
    if !renderer.recorder.recording do return

    recorder := &renderer.recorder
    renderer.recorder.recording = false

    os.close(recorder.pipe)
    recorder.pipe = nil

    // wait must be after the close, or this deadlocks. process_wait also releases the process handle
    state, err := os.process_wait(recorder.process)
    if err != nil {
        log.errorf("Failed to wait on ffmpeg: %v", err)
    } else if !state.success {
        log.errorf("ffmpeg exited with code %d", state.exit_code)
    }

    recorder.pipe = nil
    recorder.process = {}
    log.infof("Recording Ended.")
}

@(private="file")
capture_send_recorded_image :: proc(renderer: ^Renderer, extent: [2]u32) {
    recorder := &renderer.recorder
    capture_buffer := &renderer.recorder.capture_buffers[renderer.frame_index]
    capture_extent: [2]u32 = extent

    total_bytes := int(capture_extent.x * capture_extent.y * NUM_CHANNELS)
    image_data_ptr := mem.slice_ptr((^u8)(capture_buffer.data_ptr), total_bytes)

    // Pipe writes go short as soon as the pipe buffer fills, which at 8 MB a frame is
    // every frame, so loop until the whole thing is out.
    for written := 0; written < total_bytes; {
        bytes_written, err := os.write(recorder.pipe, image_data_ptr[written:])
        if err != nil {
            log.errorf("Lost the ffmpeg pipe: %v", err)
            capture_end_recording(renderer)
            return
        }
        written += bytes_written
    }
}

@(private)
capture_frame:: proc(cmd: vk.CommandBuffer, renderer: ^Renderer) {
    recorder := &renderer.recorder

    // Handle the last frame's capture requests
    pending_capture := recorder.pending_captures[renderer.frame_index]
    recorder.pending_captures[renderer.frame_index] = {}
    if pending_capture.screenshot do capture_screenshot(renderer, pending_capture.extent)
    if pending_capture.video_frame && recorder.recording do capture_send_recorded_image(renderer, pending_capture.extent)

    // Record the current frame's capture requests
    capture_copy_image(cmd, renderer)
}
