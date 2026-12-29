# frozen_string_literal: true

# Runs inside Discourse, see test_bookmark_search.sh.
# A search text is plain text: "?" and ":" must reach PostgreSQL unchanged, inside
# their quotes, and the search must still find the bookmark.
RSpec.describe "Bookmark search", type: :request do
  fab!(:user) { Fabricate(:user, refresh_auto_groups: true) }

  before do
    SearchIndexer.enable
    SiteSetting.chat_enabled = true
    SiteSetting.chat_allowed_groups = Group::AUTO_GROUPS[:everyone]
    SiteSetting.data_explorer_enabled = true
    sign_in(user)
  end

  def bookmark(bookmarkable, topic: nil, name: nil)
    Fabricate(:topic_user, user:, topic:) if topic
    Fabricate(:bookmark, user:, bookmarkable:, name:)
  end

  def found(term)
    get "/u/#{user.username}/bookmarks.json", params: { q: term }
    expect(response.status).to eq(200)
    # An empty result has a different shape: no user_bookmark_list at all.
    (response.parsed_body.dig("user_bookmark_list", "bookmarks") || []).map { |b| b["id"] }
  end

  let!(:post_bookmark) do
    post = Fabricate(:post, raw: "Where is the good soup: is it served at 10:30? Yes it is")
    bookmark(post, topic: post.topic)
  end

  let!(:topic_bookmark) do
    topic = Fabricate(:topic, title: "Which bread goes with dinner: rye or wheat?")
    Fabricate(:post, topic:, raw: "Please share what you like the most")
    bookmark(topic, topic:)
  end

  let!(:chat_bookmark) do
    channel = Fabricate(:chat_channel)
    channel.add(user)
    bookmark(Fabricate(:chat_message, chat_channel: channel, message: "tea at 4:15? or later: 5?"))
  end

  let!(:query_bookmark) do
    group = Fabricate(:group, users: [user])
    query = Fabricate(:query, name: "Visits: how many?", user:)
    bookmark(Fabricate(:query_group, query:, group:))
  end

  let!(:named_bookmark) do
    post = Fabricate(:post)
    bookmark(post, topic: post.topic, name: "Read later: why? how? it's 50% \\ done")
  end

  {
    "good soup" => :post_bookmark,
    "good soup: served?" => :post_bookmark,
    "served at 10:30?" => :post_bookmark,
    "dinner: rye" => :topic_bookmark,
    "rye or wheat?" => :topic_bookmark,
    "tea at 4:15?" => :chat_bookmark,
    "4:15? or later: 5?" => :chat_bookmark,
    "Visits: how many?" => :query_bookmark,
    "later: why?" => :named_bookmark,
    "why? how? it's" => :named_bookmark,
  }.each do |term, expected|
    it "finds the #{expected} for #{term.inspect}" do
      expect(found(term)).to eq([public_send(expected).id])
    end
  end

  ["?", "??", ":", "::", "a:b", ":q", ":query?", "? ? ?", "nothing? like: this"].each do |term|
    it "answers #{term.inspect} without an error" do
      expect(found(term)).to be_an(Array)
    end
  end

  it "keeps the quoted search text unchanged in the SQL of every bookmark type" do
    term = "why? it's :q or 10:30?"
    like = "%#{term}%"
    ts_query = Search.ts_query(term:)

    types = Bookmark.registered_bookmarkables
    expect(types.map { |type| type.model.name }).to contain_exactly(
      "Post",
      "Topic",
      "Chat::Message",
      "DiscourseDataExplorer::QueryGroup",
    )

    types.each do |type|
      list = type.perform_list_query(user, Guardian.new(user))
      sql = type.perform_search_query(list, like, ts_query).to_sql
      name_sql = "bookmarks.name ILIKE #{ActiveRecord::Base.connection.quote(like)}"

      expect(sql).to include(name_sql)
      expect(sql).to include(ts_query) if [Post, Topic].include?(type.model)
    end
  end
end
