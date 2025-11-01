import client/api
import gleam/erlang/process
import gleam/float
import gleam/int
import gleam/io
import gleam/list
import gleam/option

// result not needed here; removed to silence unused-import warning
import gleam/string
import gleam/time/timestamp
import prng/random as prng_random
import prng/seed as prng_seed
import reddit_engine/engine
import reddit_engine/types

// Helper: safe get by index using index_fold (returns option.Option(a))
fn get_at(list_x: List(a), idx: Int) -> option.Option(a) {
  list.index_fold(list_x, option.None, fn(acc, item, i) {
    case acc {
      option.Some(_) -> acc
      option.None ->
        case i == idx {
          True -> option.Some(item)
          False -> option.None
        }
    }
  })
}

pub type SimulatorState {
  SimulatorState(
    engine: api.Client,
    users: List(types.UserId),
    subreddits: List(types.SubredditId),
    posts: List(types.PostId),
    messages_sent: Int,
    operations_completed: Int,
    start_time: Int,
    connected_users: List(types.UserId),
  )
}

pub type PerformanceMetrics {
  PerformanceMetrics(
    total_operations: Int,
    messages_sent: Int,
    users_created: Int,
    subreddits_created: Int,
    posts_created: Int,
    comments_created: Int,
    votes_cast: Int,
    elapsed_time_ms: Int,
    operations_per_second: Float,
  )
}

// Zipf distribution helper
// Returns weight based on rank for Zipf distribution
fn zipf_weight(rank: Int, s: Float) -> Float {
  // Zipf probability: P(rank) = 1/(rank^s * H(n,s))
  // For simplicity, we use 1/rank^s as weight
  let base = int.to_float(rank)
  case float.power(base, s) {
    Ok(p) -> 1.0 /. p
    Error(_) -> 0.0
  }
}

// Get number of members/posts based on Zipf distribution
fn zipf_based_count(
  index: Int,
  _num_items: Int,
  base_count: Int,
  s: Float,
) -> Int {
  let rank = index + 1
  let weight = zipf_weight(rank, s)
  // Higher rank (lower index) gets more members/posts
  let inv_exp = -1.0 /. s
  let multiplier = case float.power(weight, inv_exp) {
    Ok(m) -> m
    Error(_) -> 1.0
  }
  // Inverse relationship
  float.truncate(int.to_float(base_count) *. multiplier)
}

// Deterministic helpers using prng with an integer seed
fn det_int_range(from: Int, to: Int, seed_int: Int) -> Int {
  let seed = prng_seed.new(seed_int)
  prng_random.sample(prng_random.int(from, to), seed)
}

fn det_float_range(from: Float, to: Float, seed_int: Int) -> Float {
  let seed = prng_seed.new(seed_int)
  prng_random.sample(prng_random.float(from, to), seed)
}

// Simulate user registration
fn simulate_register_user(
  client: api.Client,
  username: String,
) -> Result(types.User, String) {
  api.register_user(client, username)
}

// Simulate subreddit creation
fn simulate_create_subreddit(
  client: api.Client,
  user_id: types.UserId,
  name: String,
) -> Result(types.Subreddit, String) {
  api.create_subreddit(client, user_id, name)
}

// Simulate joining subreddits with Zipf distribution
fn simulate_join_subreddits(
  client: api.Client,
  user_id: types.UserId,
  subreddits: List(types.SubredditId),
  seed: Int,
) -> Int {
  // Zipf distribution: join more popular subreddits with higher probability
  let num_to_join = det_int_range(1, list.length(subreddits), seed)
  let joined = list.take(subreddits, num_to_join)
  list.fold(joined, 0, fn(count, subreddit_id) {
    case api.join_subreddit(client, user_id, subreddit_id) {
      Ok(_) -> count + 1
      Error(_) -> count
    }
  })
}

// Simulate posting
fn simulate_post(
  client: api.Client,
  user_id: types.UserId,
  subreddit_id: types.SubredditId,
  _is_repost: Bool,
  original_post_id: option.Option(types.PostId),
  seed: Int,
) -> Result(types.Post, String) {
  let title = string.append("Post ", int.to_string(seed))
  let content = "This is a test post content"
  api.create_post(
    client,
    user_id,
    subreddit_id,
    title,
    content,
    original_post_id,
  )
}

// Simulate commenting
fn simulate_comment(
  client: api.Client,
  user_id: types.UserId,
  post_id: types.PostId,
  parent_comment_id: option.Option(types.CommentId),
  seed: Int,
) -> Result(types.Comment, String) {
  let content = string.append("Comment ", int.to_string(seed))
  api.create_comment(client, user_id, post_id, parent_comment_id, content)
}

// Simulate voting
// simulate_vote removed — voting is performed inline via api.vote_post in the flows.

pub fn run_simulation(
  num_users: Int,
  num_subreddits: Int,
  posts_per_subreddit: Int,
  zipf_parameter: Float,
) -> PerformanceMetrics {
  io.println("Starting simulation...")

  let engine_process = engine.start()
  let client = api.new(engine_process)

  // Use gleam_time timestamp for a stable wall-clock seed in milliseconds
  let ts = timestamp.system_time()
  let #(secs, nanos) = timestamp.to_unix_seconds_and_nanoseconds(ts)
  let nanos_ms = case int.divide(nanos, 1_000_000) {
    Ok(v) -> v
    Error(_) -> 0
  }
  let start_time = secs * 1000 + nanos_ms
  let seed = start_time

  // Phase 1: Register users
  io.println("Phase 1: Registering users...")
  // Spawn concurrent client processes to register users and collect results
  let collector = process.new_subject()

  // Spawn registration jobs
  let _ =
    list.fold(list.range(0, num_users), Nil, fn(_, i) {
      let username = string.append("user_", int.to_string(i))
      let _pid =
        process.spawn(fn() {
          let local_client = api.new(engine_process)
          let res = simulate_register_user(local_client, username)
          // Send the Result back to the collector subject
          let _ = process.send(collector, res)
          Nil
        })
      Nil
    })

  // Collect registration results (with a simple timeout per receive)
  let users =
    list.fold(list.range(0, num_users), [], fn(acc, _) {
      case process.receive(from: collector, within: 5000) {
        Ok(response) -> {
          case response {
            Ok(user) -> list.append(acc, [user.id])
            Error(_) -> acc
          }
        }
        Error(_) -> acc
      }
    })

  let users_created = list.length(users)
  io.println(string.append(
    string.append("Created ", int.to_string(users_created)),
    " users",
  ))

  // Phase 2: Create subreddits with Zipf distribution
  io.println("Phase 2: Creating subreddits...")
  let subreddits =
    list.range(0, num_subreddits)
    |> list.map(fn(i) {
      case list.length(users) > 0 {
        True -> {
          let creator_index = det_int_range(0, list.length(users) - 1, seed + i)
          let creator = get_at(users, creator_index)
          case creator {
            option.Some(user_id) -> {
              let subreddit_name = string.append("subreddit_", int.to_string(i))
              case simulate_create_subreddit(client, user_id, subreddit_name) {
                Ok(subreddit) -> Ok(subreddit.id)
                Error(e) -> Error(e)
              }
            }
            option.None -> Error("No creator found")
          }
        }
        False -> Error("No users available")
      }
    })
    |> list.filter_map(fn(r) { r })

  let subreddits_created = list.length(subreddits)
  io.println(string.append(
    string.append("Created ", int.to_string(subreddits_created)),
    " subreddits",
  ))

  // Phase 3: Users join subreddits (Zipf distribution)
  io.println("Phase 3: Users joining subreddits...")
  let _ =
    list.fold(users, 0, fn(acc, user_id) {
      let join_count =
        simulate_join_subreddits(client, user_id, subreddits, seed + acc)
      acc + join_count
    })

  // Phase 4: Create posts (more posts in popular subreddits)
  io.println("Phase 4: Creating posts...")
  let posts =
    list.index_fold(subreddits, [], fn(acc, subreddit_id, subreddit_index) {
      // Popular subreddits get more posts (Zipf distribution)
      let posts_for_subreddit =
        zipf_based_count(
          subreddit_index,
          list.length(subreddits),
          posts_per_subreddit,
          zipf_parameter,
        )

      let posts_in_subreddit =
        list.fold(list.range(0, posts_for_subreddit), acc, fn(acc2, i) {
          case list.length(users) > 0 {
            True -> {
              let author_index =
                det_int_range(0, list.length(users) - 1, seed + i)
              let author = get_at(users, author_index)
              case author {
                option.Some(user_id) -> {
                  let is_repost = det_float_range(0.0, 1.0, seed + i) <. 0.1
                  let original_post = case is_repost {
                    True -> {
                      case list.length(acc2) > 0 {
                        True -> {
                          let post_index =
                            det_int_range(
                              0,
                              list.length(acc2) - 1,
                              seed + i + 1000,
                            )
                          get_at(acc2, post_index)
                        }
                        False -> option.None
                      }
                    }
                    False -> option.None
                  }
                  case
                    simulate_post(
                      client,
                      user_id,
                      subreddit_id,
                      is_repost,
                      original_post,
                      seed + i,
                    )
                  {
                    Ok(post) -> list.append(acc2, [post.id])
                    Error(_) -> acc2
                  }
                }
                option.None -> acc2
              }
            }
            False -> acc2
          }
        })
      posts_in_subreddit
    })

  let posts_created = list.length(posts)
  io.println(string.append(
    string.append("Created ", int.to_string(posts_created)),
    " posts",
  ))

  // Phase 5: Create comments
  io.println("Phase 5: Creating comments...")
  let comments_created =
    list.fold(posts, 0, fn(acc, post_id) {
      let num_comments = det_int_range(0, 10, seed + acc)
      let added =
        list.fold(list.range(0, num_comments), 0, fn(acc2, i) {
          case list.length(users) > 0 {
            True -> {
              let commenter_index =
                det_int_range(0, list.length(users) - 1, seed + acc2 + i)
              let commenter = get_at(users, commenter_index)
              case commenter {
                option.Some(user_id) -> {
                  case
                    simulate_comment(
                      client,
                      user_id,
                      post_id,
                      option.None,
                      seed + acc2 + i,
                    )
                  {
                    Ok(_) -> acc2 + 1
                    Error(_) -> acc2
                  }
                }
                option.None -> acc2
              }
            }
            False -> acc2
          }
        })
      acc + added
    })
  io.println(string.append(
    string.append("Created ", int.to_string(comments_created)),
    " comments",
  ))

  // Phase 6: Voting
  io.println("Phase 6: Casting votes...")
  let votes_cast =
    list.fold(posts, 0, fn(acc, post_id) {
      let num_votes = det_int_range(0, 20, seed + acc)
      let added =
        list.fold(list.range(0, num_votes), 0, fn(acc2, i) {
          case list.length(users) > 0 {
            True -> {
              let voter_index =
                det_int_range(0, list.length(users) - 1, seed + acc2 + i)
              let voter = get_at(users, voter_index)
              case voter {
                option.Some(user_id) -> {
                  let vote_type = case det_int_range(0, 1, seed + acc2 + i) {
                    0 -> types.Upvote
                    _ -> types.Downvote
                  }
                  case api.vote_post(client, user_id, post_id, vote_type) {
                    Ok(_) -> acc2 + 1
                    Error(_) -> acc2
                  }
                }
                option.None -> acc2
              }
            }
            False -> acc2
          }
        })
      acc + added
    })
  io.println(string.append(
    string.append("Cast ", int.to_string(votes_cast)),
    " votes",
  ))

  // Use gleam_time to compute end time in ms (consistent with start_time)
  let ts2 = timestamp.system_time()
  let #(secs2, nanos2) = timestamp.to_unix_seconds_and_nanoseconds(ts2)
  let nanos2_ms = case int.divide(nanos2, 1_000_000) {
    Ok(v) -> v
    Error(_) -> 0
  }
  let end_time = secs2 * 1000 + nanos2_ms
  let elapsed_time_ms = end_time - start_time
  let elapsed_time_sec = int.to_float(elapsed_time_ms) /. 1000.0
  let operations_per_second =
    int.to_float(posts_created + comments_created + votes_cast)
    /. elapsed_time_sec

  io.println(string.append(
    string.append("Simulation completed in ", int.to_string(elapsed_time_ms)),
    " ms",
  ))
  io.println(string.append(
    "Operations per second: ",
    float.to_string(operations_per_second),
  ))

  PerformanceMetrics(
    total_operations: posts_created + comments_created + votes_cast,
    messages_sent: posts_created + comments_created + votes_cast,
    users_created: users_created,
    subreddits_created: subreddits_created,
    posts_created: posts_created,
    comments_created: comments_created,
    votes_cast: votes_cast,
    elapsed_time_ms: elapsed_time_ms,
    operations_per_second: operations_per_second,
  )
}
