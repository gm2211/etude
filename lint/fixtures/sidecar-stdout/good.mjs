export function report(frame, write) {
  write(frame);
  process.stderr.write('sent\n');
}
