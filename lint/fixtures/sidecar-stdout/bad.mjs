export function report(frame) {
  process.stdout.write(JSON.stringify(frame) + '\n');
  console.log('sent', frame.id);
}
