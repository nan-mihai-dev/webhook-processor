# This file is auto-generated from the current state of the database. Instead
# of editing this file, please use the migrations feature of Active Record to
# incrementally modify your database, and then regenerate this schema definition.
#
# This file is the source Rails uses to define your schema when running `bin/rails
# db:schema:load`. When creating a new database, `bin/rails db:schema:load` tends to
# be faster and is potentially less error prone than running all of your
# migrations from scratch. Old migrations may fail to apply correctly if those
# migrations use external dependencies or application code.
#
# It's strongly recommended that you check this file into your version control system.

ActiveRecord::Schema[8.1].define(version: 2026_12_26_160000) do
  # These are extensions that must be enabled in order to support this database
  enable_extension "pg_catalog.plpgsql"

  create_table "parcels", force: :cascade do |t|
    t.datetime "created_at", null: false
    t.datetime "last_checked_at"
    t.datetime "last_event_at", null: false
    t.string "source", null: false
    t.string "status", null: false
    t.string "tracking_number", null: false
    t.datetime "updated_at", null: false
    t.index ["source", "tracking_number"], name: "index_parcels_on_source_and_tracking_number", unique: true
  end

  create_table "webhooks", force: :cascade do |t|
    t.datetime "created_at", null: false
    t.string "event_type", null: false
    t.string "external_id", null: false
    t.text "last_error"
    t.jsonb "payload", default: {}, null: false
    t.datetime "processed_at"
    t.datetime "processing_started_at"
    t.integer "reenqueue_count", default: 0, null: false
    t.string "source", null: false
    t.string "status", default: "pending"
    t.datetime "updated_at", null: false
    t.index ["created_at"], name: "index_webhooks_on_created_at"
    t.index ["source", "external_id"], name: "index_webhooks_on_source_and_external_id", unique: true
    t.index ["source"], name: "index_webhooks_on_source"
    t.index ["status"], name: "index_webhooks_on_status"
  end
end
