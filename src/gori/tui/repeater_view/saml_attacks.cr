# The SAML tab's half of the SAML ATTACKS card (`SamlAttackPicker`): which document the variants
# are built from, and putting one into DECODED.
# Reopens Gori::Tui::RepeaterView (see tui/repeater_view.cr).
class Gori::Tui::RepeaterView
  # What a pick replaces: a document of the tab's own, a variant, or one changed by hand.
  enum SamlHolds
    Original
    Variant
    Edited
  end

  record SamlAttackSource, xml : String, holds : SamlHolds, redirect : Bool, name_id : String, last : String?

  def saml_mode? : Bool
    @decode_kind == :saml
  end

  # What the card opens on, or why it cannot. Reads only: Esc on the card leaves the tab as it was.
  #
  # Once DECODED holds a variant, the next one starts from the document that variant was built
  # from, hand edits or not: a forged copy with its NameID changed would otherwise be the base of
  # the next variant, which then carries both copies.
  def saml_attack_source : SamlAttackSource | String
    return "not a SAML tab" unless saml_mode?
    return "hex mode active — leave it first" if request_hex?
    xml = @decoded.wire_text
    redirect = @saml_binding == :redirect
    if @req_pane == :envelope # an edit made there has not reached DECODED yet
      return "the envelope holds no readable SAML message" unless doc = saml_envelope_doc
      # Chunked or compressed: the message was read from the decoded body, and there is no pair in
      # the wire form to put a variant into.
      return "the body is chunked or compressed, so a variant cannot be written back" if doc.projected
      redirect = doc.binding == :redirect
      return SamlAttackSource.new(doc.xml, :original, redirect, @saml_name_id, nil) if doc.xml != xml
    elsif !saml_param_present?
      return "the envelope no longer holds #{@saml_param}"
    end
    base = @saml_base
    holds = case
            when base.nil?                       then SamlHolds::Original
            when @saml_placed.has_key?(xml.hash) then SamlHolds::Variant
            else                                      SamlHolds::Edited
            end
    SamlAttackSource.new(base || xml, holds, redirect, @saml_name_id, @saml_last_attack)
  end

  # Put a variant of `source` into DECODED as ONE undoable edit. Nothing is sent. Returns the status.
  def place_saml_attack(name : String, xml : String, source : String, name_id : String) : String
    switch_req_pane(:decoded) # re-reads the envelope, which is what `source` was read from
    if xml != @decoded.wire_text
      @decoded.replace_all(xml, 0)
      @decoded_dirty = true
      @req_read.clear_selection
      @req_read.sync_from(@decoded)
    end
    @saml_base = source
    @saml_placed[xml.hash] = source
    @saml_last_attack = name
    @saml_name_id = name_id
    length = @auto_content_length || @saml_location == :query ? "" : " · Content-Length stays as typed"
    "#{name} is in DECODED — send it with #{send_hint}#{length}"
  end

  # DECODED was given another document, and its undo history went with the old one.
  private def forget_saml_variants : Nil
    @saml_base = nil
    @saml_placed.clear
  end

  # After an undo in DECODED: at a variant again, the next one starts from what that was built
  # from; at the original again, later edits belong to it.
  private def saml_variants_undone : Nil
    return if @saml_placed.empty?
    xml = @decoded.wire_text
    if base = @saml_placed[xml.hash]?
      @saml_base = base
    elsif xml == @saml_base
      @saml_base = nil
    end
  end
end
