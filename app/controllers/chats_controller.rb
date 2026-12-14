# frozen_string_literal: true

class ChatsController < ApplicationController
  MODELS = [
    {
      id: "claude-haiku-4-5-20251001",
      display_name: "Claude Haiku 4.5",
      tagline: "Fast & lightweight",
      description: "Best for quick questions and simple tasks where speed matters most.",
      strengths: [ "Fastest response times", "Most economical", "Good for high-volume use" ],
      limitations: [ "Less nuanced reasoning", "May miss subtlety in complex prompts" ]
    },
    {
      id: "claude-sonnet-4-6",
      display_name: "Claude Sonnet 4.6",
      tagline: "Previous default",
      description: "Reliable for all social media drafting, scheduling, and content management.",
      strengths: [ "Strong writing & reasoning", "Handles all tools reliably", "Good speed/quality balance" ],
      limitations: [ "Slower than Haiku", "Overkill for very simple lookups" ]
    },
    {
      id: "claude-sonnet-5",
      display_name: "Claude Sonnet 5",
      tagline: "Balanced — default",
      description: "Next-generation Sonnet for drafting, scheduling, and content management, at a lower price than Sonnet 4.6.",
      strengths: [ "Newest Sonnet generation", "Cheaper per token than Sonnet 4.6", "Good speed/quality balance" ],
      limitations: [ "Slower than Haiku", "Overkill for very simple lookups" ]
    },
    {
      id: "claude-opus-4-8",
      display_name: "Claude Opus 4.8",
      tagline: "Most capable",
      description: "Best for complex creative writing, multi-step workflows, and nuanced reasoning.",
      strengths: [ "Highest quality output", "Best at nuanced writing", "Strongest multi-step reasoning" ],
      limitations: [ "Slowest response time", "Most expensive per request" ]
    },
    {
      id: "claude-opus-5",
      display_name: "Claude Opus 5",
      tagline: "Newest Opus",
      description: "Next-generation Opus for the hardest writing and multi-step work, at the same price as Opus 4.8.",
      strengths: [ "Newest Opus generation", "Best at nuanced writing", "Strongest multi-step reasoning" ],
      limitations: [ "Slowest response time", "Most expensive per request" ]
    }
  ].freeze

  # A conversation is resent in full on every turn, so its context size is what drives cost.
  # Past this many tokens we start a fresh chat instead of letting one thread grow without
  # bound — two runaway threads accounted for roughly 90% of one month's API spend.
  MAX_CONTEXT_TOKENS = 120_000

  before_action :set_chat
  helper_method :available_models

  # GET /chat
  def chat
    @messages = log_messages
  end

  # GET /chat/messages?chat_id=
  #
  # The log as it stands now, for a page that may have missed broadcasts: Turbo Streams are
  # never replayed, so anything sent while the socket was down (laptop asleep, phone in the
  # background, a deploy) or before the page subscribed is otherwise lost for good. The page
  # calls this each time its stream (re)subscribes. If the conversation it shows is gone,
  # it reloads instead, so it ends up on the chat the next message would go to.
  def messages
    if shown_chat_id == @chat.id
      render turbo_stream: turbo_stream.update(
        "chat-messages",
        partial: "chats/log",
        locals: { messages: log_messages, thinking: params[:thinking].present? && awaiting_reply? }
      )
    else
      render turbo_stream: turbo_stream.refresh(request_id: nil)
    end
  end

  # POST /chat/messages
  def create_message
    content = params[:content].to_s.strip
    upload = params[:attachment]

    if content.blank?
      redirect_to chat_path, alert: "Message cannot be blank." and return
    end

    shown = shown_chat_id
    roll_conversation_if_oversized

    if upload.present?
      media_asset = create_media_asset_from_upload(upload)
      @chat.ask_later(content, with: media_asset.file)
    else
      @chat.add_message(role: :user, content: content)
    end

    broadcast_thinking
    ChatCompletionJob.perform_later(@chat.id)

    # The page is subscribed to the stream of the chat it shows. If this message went to
    # another one (the context rolled over, or the chat was cleared in another tab), nothing
    # it receives would ever show it, so load the page again on the right chat.
    return redirect_to(chat_path, status: :see_other) if shown != @chat.id

    respond_to do |format|
      format.turbo_stream do
        render turbo_stream: turbo_stream.replace(
          "chat-form",
          partial: "chats/form",
          locals: { chat: @chat }
        )
      end
      format.html { redirect_to chat_path }
    end
  end

  # POST /chat/model
  def select_model
    model_id = params[:model_id]
    return redirect_to chat_path, alert: "Unknown model." unless valid_model?(model_id)

    session[:chat_model] = model_id
    @chat.with_model(model_id, provider: "anthropic", assume_model_exists: true)

    redirect_to chat_path
  end

  # DELETE /chat
  def destroy
    @chat.destroy
    # Start the fresh chat now: left empty, the session would fall back to the user's
    # previous conversation rather than a new one.
    @chat = build_chat
    session[:chat_id] = @chat.id
    redirect_to chat_path, notice: "Chat cleared. A new conversation has been started."
  end

  private

  # The chat a request acts on is the one the page shows (its forms send chat_id), so a
  # second tab, or a tab left open across a Clear, can't post into or clear a different
  # conversation than the one on screen. Without one it's the session's chat, then the
  # user's newest: the session cookie ends with the browser session, and losing it used to
  # leave the conversation behind for a blank one.
  def set_chat
    chat = owned_chat(params[:chat_id]) || owned_chat(session[:chat_id]) || latest_chat || build_chat
    reconcile_model_with_mode(chat)
    session[:chat_id] = chat.id
    @chat = chat
  end

  def owned_chat(id)
    Chat.find_by(id: id, user: Current.user) if id.present?
  end

  def latest_chat
    Chat.where(user: Current.user).order(id: :desc).first
  end

  # The chat the page making this request shows, before anything here changes it.
  def shown_chat_id
    params[:chat_id].present? ? params[:chat_id].to_i : @chat.id
  end

  # What the page shows, and the same set the live broadcasts add: the user's messages and
  # the assistant's text. System prompts, tool results and tool-only turns stay out, which
  # also keeps large tool payloads from being rendered as Markdown on every load.
  def log_messages
    @chat.messages
         .where(role: %w[user assistant])
         .where.not(content: [ nil, "" ])
         .with_attached_attachments
         .order(:id)
         .to_a
  end

  # A reply is still owed while the newest message is the user's, a tool result, or an
  # assistant turn that called tools.
  def awaiting_reply?
    last = @chat.messages.where.not(role: "system").order(:id).last
    return false unless last

    last.role.to_s != "assistant" || last.ruby_llm_tool_calls.exists?
  end

  # The models the picker offers: the local server's model while LocalLlm is on (it can't
  # serve a Claude model ID), the Claude lineup otherwise.
  def available_models
    LocalLlm.enabled? ? [ LocalLlm.model_entry ] : MODELS
  end

  # A chat keeps the model it was created with, so flipping LOCAL_LLM_URL between server
  # restarts would send a Claude model ID to the local server, or the local alias to
  # Anthropic. Move a chat that crossed that line onto a model the current mode can serve;
  # chats already on the right side are left exactly as they are.
  def reconcile_model_with_mode(chat)
    on_local_model = chat.model&.model_id == LocalLlm.model_id
    return if on_local_model == LocalLlm.enabled?

    chat.with_model(model_for_current_mode, provider: "anthropic", assume_model_exists: true)
  end

  # Decided per request: SocialMediaPostAgent.model is fixed when the class loads, and the
  # session's preferred Claude model has to survive a stretch in local mode.
  def model_for_current_mode
    return LocalLlm.model_id if LocalLlm.enabled?

    preferred = session[:chat_model]
    valid_model?(preferred) ? preferred : SocialMediaPostAgent.model[:model]
  end

  def build_chat
    chat = SocialMediaPostAgent.create!(user: Current.user)
    chat.update!(user: Current.user)
    preferred = session[:chat_model]
    if valid_model?(preferred) && preferred != chat.model_id
      chat.with_model(preferred, provider: "anthropic", assume_model_exists: true)
    end
    chat
  end

  # Start a fresh conversation once the current one's context grows too large.
  # Rolling happens as a new message is sent, so the thread on screen stays readable
  # until the user actually continues it.
  def roll_conversation_if_oversized
    return if conversation_tokens < MAX_CONTEXT_TOKENS

    @chat = build_chat
    session[:chat_id] = @chat.id
    flash[:notice] = "Started a new conversation — the previous one got long enough to slow down and get expensive."
  end

  # Size of the context the API last saw for this chat. The provider reports it per
  # call, so the newest successful usage entry is an exact measure rather than an estimate.
  # Anthropic splits the prompt across three counters -- uncached input, cache reads and
  # cache writes -- so all three have to be summed to get the whole context back.
  def conversation_tokens
    last = @chat.ruby_llm_usages.where(operation: "chat", status: "succeeded").last
    return 0 unless last

    last.input_tokens.to_i + last.cache_read_tokens.to_i + last.cache_write_tokens.to_i
  end

  def valid_model?(model_id)
    available_models.any? { |m| m[:id] == model_id }
  end

  def create_media_asset_from_upload(upload)
    asset = MediaAsset.create!(
      external_id: SecureRandom.uuid,
      media_type: :image,
      status: :processed,
      first_seen_at: Time.current,
      mime_type: upload.content_type,
      file_size: upload.size
    )
    asset.file.attach(io: upload, filename: upload.original_filename, content_type: upload.content_type, key: "Images From Chat/#{SecureRandom.base36}")
    asset
  end

  def broadcast_thinking
    Turbo::StreamsChannel.broadcast_append_to(
      stream_name,
      target: "chat-messages",
      partial: "chats/thinking"
    )
  end

  def stream_name
    "chat_#{@chat.id}"
  end
end
