require "./note_detail_overlay"
require "./activity_view"

module Gori::Tui
  # Metadata scrolls with the message so even a long actor name can be read
  # on a narrow terminal. Only the displayed fields are copied.
  class EventDetailOverlay < TextDetailOverlay
    def initialize(row : Store::EventRow)
      @id = row.id
      text = String.build do |io|
        io << "Time    " << LocalTime.format(row.created_at, "%Y-%m-%d %H:%M:%S") << '\n'
        io << "Source  " << ActivityView.act_one_line(row.source) << '\n'
        io << "Kind    " << ActivityView.act_one_line(row.kind) << '\n'
        io << "Actor   " << ActivityView.act_actor_text(row) << '\n'
        io << "Level   " << ActivityView.act_one_line(row.level) << "\n\n"
        io << row.message
      end
      super(text)
    end

    def key : OverlayKind
      OverlayKind::EventDetail
    end

    def title : String
      "EVENT DETAIL"
    end

    def copy_text : String
      @body_text
    end

    private def border_label : String
      "##{@id}"
    end

    private def list_offset : Int32
      1
    end
  end
end
