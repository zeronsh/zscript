package native

import "base:intrinsics"
import "base:runtime"
import "core:os"
import "core:strings"
import "core:sync"
import "core:sync/chan"
import "core:thread"

// Regular-file I/O on helper threads (spec §20.2: operations the OS can't make non-blocking
// run on a small pool, two threads, libuv's division). The engines use a job only when another
// fiber is ready to run: the reading fiber is requeued as if it had yielded, the others run
// meanwhile, and when its turn comes it takes the result (waiting only if the helper isn't done).
// The interleaving is therefore the one `yield` gives, whatever the disk's speed: deterministic.

File_Op :: enum u8 {
	Read,       // `data` out
	Read_Bytes, // the same; the engine wraps it as `Bytes`
	Write,      // `data` in
	Write_Bytes,
	Append,
	Copy,       // `path` to `path2`
}

File_Job :: struct {
	op:       File_Op,
	path:     string,
	path2:    string,
	data:     string, // input for writes, output for reads
	err:      os.Error, // Read, Write
	fs_err:   Fs_Error, // Append, Copy
	fs_msg:   string,
	done:     sync.Sema,
	group:    ^sync.Wait_Group, // the VM's jobs in flight (its barrier waits for them)
	// 0 running, 1 done, 2 abandoned (its fiber was cancelled): whoever comes second frees it
	state:    i32,
}

@(private)
file_queue: chan.Chan(^File_Job)
@(private)
file_once: sync.Once

@(private)
file_worker :: proc() {
	context.allocator = runtime.heap_allocator()
	for {
		job, ok := chan.recv(file_queue)
		if !ok do return
		file_job_run(job)
		if job.group != nil do sync.wait_group_done(job.group)
		if _, ok2 := intrinsics.atomic_compare_exchange_strong(&job.state, 0, 1); ok2 {
			sync.sema_post(&job.done)
		} else {
			file_job_free(job) // nobody waits for it any more
		}
		free_all(context.temp_allocator)
	}
}

@(private)
file_job_run :: proc(job: ^File_Job) {
	a := runtime.heap_allocator()
	switch job.op {
	case .Read, .Read_Bytes:
		data, err := os.read_entire_file(job.path, a)
		job.data, job.err = string(data), err
	case .Write, .Write_Bytes:
		job.err = os.write_entire_file(job.path, transmute([]u8)job.data)
	case .Append:
		job.fs_err, job.fs_msg = fs_append(job.path, job.data)
		job.fs_msg = strings.clone(job.fs_msg, a)
	case .Copy:
		job.fs_err, job.fs_msg = fs_copy(job.path, job.path2)
		job.fs_msg = strings.clone(job.fs_msg, a)
	}
}

// Starts `op` on a helper thread; the strings are copied.
file_job_start :: proc(op: File_Op, path: string, path2 := "", data := "", group: ^sync.Wait_Group = nil) -> ^File_Job {
	sync.once_do(&file_once, proc() {
		file_queue, _ = chan.create(chan.Chan(^File_Job), 256, runtime.heap_allocator())
		for _ in 0 ..< 2 do thread.create_and_start(file_worker, self_cleanup = true)
	})
	a := runtime.heap_allocator()
	job := new(File_Job, a)
	job.op = op
	job.path = strings.clone(path, a)
	job.path2 = strings.clone(path2, a)
	if op == .Write || op == .Write_Bytes || op == .Append do job.data = strings.clone(data, a)
	if group != nil do sync.wait_group_add(group, 1)
	job.group = group
	if !chan.send(file_queue, job) {
		file_job_run(job) // the queue is closed: do it here
		if group != nil do sync.wait_group_done(group)
		job.state = 1
		sync.sema_post(&job.done)
	}
	return job
}

// Waits for the job to finish. The job stays the caller's: read its fields, then free it.
file_job_wait :: proc(job: ^File_Job) {
	sync.sema_wait(&job.done)
}

// Frees a job its fiber no longer waits for: a running one is freed by its worker.
file_job_abandon :: proc(job: ^File_Job) {
	if _, ok := intrinsics.atomic_compare_exchange_strong(&job.state, 0, 2); !ok do file_job_free(job)
}

file_job_free :: proc(job: ^File_Job) {
	a := runtime.heap_allocator()
	delete(job.path, a)
	delete(job.path2, a)
	delete(job.data, a)
	if job.op == .Append || job.op == .Copy do delete(job.fs_msg, a)
	free(job, a)
}
