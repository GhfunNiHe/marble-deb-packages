/* SPDX-License-Identifier: LGPL-2.1-or-later */
/* Contrast-detect autofocus for SoftISP cameras with an ancillary VCM. */

#include "algorithm.h"

#include <algorithm>
#include <array>
#include <limits>
#include <numeric>
#include <optional>

#include <libcamera/base/log.h>

#include <libcamera/control_ids.h>

namespace libcamera {

namespace ipa::softisp::algorithms {

LOG_DEFINE_CATEGORY(IPASoftIspAf)

class Af final : public Algorithm
{
public:
	int init(IPAContext &context, const ValueNode &tuning) override;
	void queueRequest(IPAContext &, uint32_t, IPAFrameContext &frameContext,
			  const ControlList &controls) override;
	void process(IPAContext &context, uint32_t frame, IPAFrameContext &frameContext,
		     const SwIspStats *stats, ControlList &metadata) override;

private:
	void move(IPAContext &context, uint32_t frame, int32_t position);
	void scan(IPAContext &context, uint32_t frame, double score);
	void beginScan(uint32_t frame, bool retry = false);
	void finishScan(bool focused, std::optional<double> score);

	enum class Phase { Settle, Coarse, Fine, Verify };
	Phase phase_ = Phase::Settle;

	/* All actuator positions are V4L2 control units, never dioptres. */
	int32_t minimum_ = 0;
	int32_t maximum_ = 0;
	int32_t fallback_ = 0;
	int32_t coarseStep_ = 0;
	int32_t step_ = 0;
	int32_t end_ = 0;
	int32_t position_ = -1;
	int32_t bestPosition_ = 0;
	int32_t mode_ = controls::AfModeContinuous;
	int32_t state_ = controls::AfStateIdle;
	int32_t pause_ = controls::AfPauseStateRunning;
	uint32_t movedAt_ = 0;
	unsigned int focusSamples_ = 0;
	int changes_ = 0;
	double coarseBest_ = 0;
	double best_ = 0;
	double worst_ = 0;
	std::optional<double> reference_;
	double focusScoreSum_ = 0;
	bool retried_ = false;
};

int Af::init(IPAContext &context, const ValueNode &tuning)
{
	const auto &range = context.focusRange;
	if (range.minimum >= range.maximum)
		return 0;

	minimum_ = tuning["minimum"].get<int32_t>(-1);
	maximum_ = tuning["maximum"].get<int32_t>(-1);
	fallback_ = tuning["initial"].get<int32_t>(-1);
	if (minimum_ < 0 || minimum_ < range.minimum || maximum_ > range.maximum ||
	    fallback_ <= minimum_ || fallback_ >= maximum_) {
		LOG(IPASoftIspAf, Warning) << "Invalid autofocus range, disabling autofocus";
		return 0;
	}

	/* Seven coarse samples cover the full range, including both ends. */
	coarseStep_ = std::max(1, (maximum_ - minimum_) / 6);
	context.ctrlMap[&controls::AfMode] = ControlInfo(
		std::array{ ControlValue(controls::AfModeAuto), ControlValue(controls::AfModeContinuous) },
		ControlValue(controls::AfModeContinuous));
	context.ctrlMap[&controls::AfTrigger] = ControlInfo(controls::AfTriggerValues,
							    ControlValue(controls::AfTriggerCancel));
	context.ctrlMap[&controls::AfPause] = ControlInfo(controls::AfPauseValues,
							  ControlValue(controls::AfPauseResume));
	LOG(IPASoftIspAf, Info) << "Enabled autofocus, DAC range " << minimum_ << ".." << maximum_;
	return 0;
}

void Af::queueRequest(IPAContext &, uint32_t, IPAFrameContext &frameContext,
		      const ControlList &controls)
{
	frameContext.af.mode = controls.get(controls::AfMode);
	frameContext.af.trigger = controls.get(controls::AfTrigger);
	frameContext.af.pause = controls.get(controls::AfPause);
}

void Af::move(IPAContext &context, uint32_t frame, int32_t position)
{
	focusSamples_ = 0;
	focusScoreSum_ = 0;
	if (position == position_)
		return;

	position_ = position;
	movedAt_ = frame;
	context.focusRequest = position;
	LOG(IPASoftIspAf, Debug) << "Frame " << frame << ": set DAC " << position;
}

void Af::beginScan(uint32_t frame, bool retry)
{
	state_ = controls::AfStateScanning;
	phase_ = Phase::Settle;
	retried_ = retry;
	step_ = coarseStep_;
	end_ = maximum_;
	bestPosition_ = fallback_;
	coarseBest_ = 0;
	best_ = 0;
	worst_ = 2;
	changes_ = 0;

	focusSamples_ = 0;
	position_ = -1;
	movedAt_ = frame;
}

void Af::finishScan(bool focused, std::optional<double> score)
{
	state_ = focused ? controls::AfStateFocused : controls::AfStateFailed;
	reference_ = score;
	changes_ = 0;
	if (pause_ == controls::AfPauseStatePausing)
		pause_ = controls::AfPauseStatePaused;
}

void Af::scan(IPAContext &context, uint32_t frame, double score)
{
	if (phase_ == Phase::Settle) {
		/* Keep the restored focus until two usable samples in continuous mode. */
		if (mode_ == controls::AfModeContinuous && ++focusSamples_ < 2)
			return;
		phase_ = Phase::Coarse;
		move(context, frame, minimum_);
		return;
	}

	/* Sample each settled position once, then confirm the winner twice. */
	if (phase_ == Phase::Verify) {
		focusScoreSum_ += score;
		if (++focusSamples_ < 2)
			return;
		score = focusScoreSum_ / focusSamples_;

		const double peak = std::max(coarseBest_, best_);
		bool focused = best_ > 1.05 * worst_ && score > 1.05 * worst_ &&
			       score >= 0.9 * peak;

		/* A changing scene can invalidate a measured peak. Retry at most once. */
		if (peak > 1.05 * worst_ && !focused && score > 0 && !retried_ &&
		    pause_ == controls::AfPauseStateRunning) {
			beginScan(frame, true);
			return;
		}
		finishScan(focused, score);
		return;
	}

	if (score > best_) {
		best_ = score;
		bestPosition_ = position_;
	}
	worst_ = std::min(worst_, score);
	if (position_ < end_) {
		move(context, frame, position_ + std::min(step_, end_ - position_));
		return;
	}

	if (phase_ == Phase::Coarse && coarseStep_ >= 4 && best_ > 1.05 * worst_) {
		phase_ = Phase::Fine;
		/* Remeasure the coarse winner on equal terms with its neighbours. */
		coarseBest_ = best_;
		best_ = 0;
		step_ = coarseStep_ / 4;
		int32_t radius = coarseStep_ / 2;
		end_ = bestPosition_ + std::min(radius, maximum_ - bestPosition_);
		move(context, frame, std::max(minimum_, bestPosition_ - radius));
		return;
	}

	phase_ = Phase::Verify;
	move(context, frame, best_ > 1.05 * worst_ ? bestPosition_ : fallback_);
}

void Af::process(IPAContext &context, uint32_t frame, IPAFrameContext &frameContext,
		 const SwIspStats *stats, ControlList &metadata)
{
	if (!coarseStep_)
		return;

	const auto &request = frameContext.af;
	bool validMode = request.mode == controls::AfModeAuto || request.mode == controls::AfModeContinuous;
	if (context.resetFocus || (validMode && *request.mode != mode_)) {
		mode_ = validMode ? *request.mode : static_cast<int32_t>(controls::AfModeContinuous);
		context.resetFocus = false;
		pause_ = controls::AfPauseStateRunning;
		state_ = controls::AfStateIdle;
	}

	/* A failed write invalidates this scan. Allow a new explicit trigger. */
	if (context.focusError && state_ == controls::AfStateScanning)
		finishScan(false, std::nullopt);

	if (mode_ == controls::AfModeAuto) {
		if (request.trigger == controls::AfTriggerStart && state_ != controls::AfStateScanning)
			beginScan(frame);
		else if (request.trigger == controls::AfTriggerCancel && state_ == controls::AfStateScanning)
			state_ = controls::AfStateIdle;
	} else if (mode_ == controls::AfModeContinuous) {
		if (state_ == controls::AfStateIdle)
			beginScan(frame);

		if (request.pause == controls::AfPauseResume) {
			pause_ = controls::AfPauseStateRunning;
		} else if (request.pause == controls::AfPauseImmediate) {
			pause_ = controls::AfPauseStatePaused;
			/* Keep the current position, but do not mix samples across a pause. */
			focusSamples_ = 0;
			focusScoreSum_ = 0;
			changes_ = 0;
		} else if (request.pause == controls::AfPauseDeferred &&
			   pause_ != controls::AfPauseStatePaused) {
			pause_ = state_ == controls::AfStateScanning
					 ? controls::AfPauseStatePausing : controls::AfPauseStatePaused;
		}
	}

	/* Stats arrive every fourth frame. Ignore frames already in flight at move time. */
	if (stats->valid && !context.focusError && pause_ != controls::AfPauseStatePaused &&
	    frame - movedAt_ >= 3) {
		/*
		 * Black-level noise can have a high normalized gradient. Require at
		 * least 1% above the black-level bin, or 2% to resume after darkness.
		 */
		const auto &hist = stats->yHistogram;
		auto first = hist.begin() + context.activeState.blc.level * hist.size() / 256 + 1;
		uint64_t lit = std::accumulate(first, hist.end(), uint64_t{ 0 });
		uint64_t total = std::accumulate(hist.begin(), first, lit);
		bool recovering = state_ == controls::AfStateFailed && reference_ == 0.0;
		bool signal = stats->lumaEnergy && total && lit * 100 >= (recovering ? 2 : 1) * total;
		double score = signal ? static_cast<double>(stats->gradientEnergy) / stats->lumaEnergy : 0;
		const double fom = std::clamp(score * 1000000.0, 0.0,
					       static_cast<double>(std::numeric_limits<int32_t>::max()));
		metadata.set(controls::FocusFoM, static_cast<int32_t>(fom));
		LOG(IPASoftIspAf, Debug) << "Frame " << frame << ": contrast " << score
					 << ", lit " << lit << "/" << total;
		if (state_ == controls::AfStateScanning) {
			if (signal) {
				changes_ = 0;
				scan(context, frame, score);
			} else if (phase_ == Phase::Settle || ++changes_ >= 2) {
				/* Ignore a single dark sample while the lens is moving. */
				if (phase_ != Phase::Settle)
					move(context, frame, fallback_);
				finishScan(false, 0);
			}
		} else if (mode_ == controls::AfModeContinuous && reference_) {
			/*
			 * React earlier to lost detail than to a sharper scene. Count
			 * only consecutive changes in the same direction.
			 */
			const double reference = *reference_;
			if (score < 0.875 * reference)
				changes_ = std::min(changes_, 0) - 1;
			else if (score > 1.25 * reference)
				changes_ = std::max(changes_, 0) + 1;
			else
				changes_ = 0;

			if (changes_ <= -3 || changes_ >= 3) {
				if (signal)
					beginScan(frame);
				else
					finishScan(false, 0);
			}
		}
	}

	metadata.set(controls::AfMode, mode_);
	metadata.set(controls::AfState, state_);
	if (mode_ == controls::AfModeContinuous)
		metadata.set(controls::AfPauseState, pause_);
}

REGISTER_IPA_ALGORITHM(Af, "Af")

} /* namespace ipa::softisp::algorithms */

} /* namespace libcamera */
