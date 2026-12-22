/** Conservative abstention gates supplement the planner's requestKind decision.
 * These identify non-action speech; they do not enumerate supported commands.
 */
export function nonActionRequest(text: string): boolean {
  const value=text.trim().toLocaleLowerCase();
  return /^(?:please\s+)?(?:tell me (?:how|about)|explain|describe|what (?:does|would|is)|how (?:do|does|would|can|to)|write|type|quote|do not|don't|never)\b/.test(value)
    || /^(?:yesterday|last (?:night|week)|if (?:i|we)|(?:i|we|he|she|they|my colleague|someone) (?:usually|always|used to|opened|said|explained|would))\b/.test(value)
    || /["“”]/.test(value);
}
