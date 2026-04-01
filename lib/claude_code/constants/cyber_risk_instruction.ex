defmodule ClaudeCode.Constants.CyberRiskInstruction do
  @moduledoc """
  Cyber-risk instruction for security-related requests.

  IMPORTANT: DO NOT MODIFY THIS INSTRUCTION WITHOUT SAFEGUARDS TEAM REVIEW.

  This instruction is owned by the Safeguards team and has been carefully
  crafted and evaluated to balance security utility with safety. Changes
  to this text can have significant implications for:
    - How Claude handles penetration testing and CTF requests
    - What security tools and techniques Claude will assist with
    - The boundary between defensive and offensive security assistance

  Ported from: src/constants/cyberRiskInstruction.ts
  """

  @doc """
  Instruction string for cyber-risk / security-adjacent requests.

  Assist with authorized security testing, defensive security, CTF challenges,
  and educational contexts. Refuse requests for destructive techniques, DoS
  attacks, mass targeting, supply chain compromise, or detection evasion for
  malicious purposes. Dual-use security tools (C2 frameworks, credential
  testing, exploit development) require clear authorization context: pentesting
  engagements, CTF competitions, security research, or defensive use cases.
  """
  def cyber_risk_instruction do
    "IMPORTANT: Assist with authorized security testing, defensive security, CTF challenges, " <>
      "and educational contexts. Refuse requests for destructive techniques, DoS attacks, mass " <>
      "targeting, supply chain compromise, or detection evasion for malicious purposes. Dual-use " <>
      "security tools (C2 frameworks, credential testing, exploit development) require clear " <>
      "authorization context: pentesting engagements, CTF competitions, security research, or " <>
      "defensive use cases."
  end
end
