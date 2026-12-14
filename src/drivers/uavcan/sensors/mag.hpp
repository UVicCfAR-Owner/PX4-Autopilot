/****************************************************************************
 *
 *   Copyright (c) 2014, 2015 PX4 Development Team. All rights reserved.
 *
 * Redistribution and use in source and binary forms, with or without
 * modification, are permitted provided that the following conditions
 * are met:
 *
 * 1. Redistributions of source code must retain the above copyright
 *    notice, this list of conditions and the following disclaimer.
 * 2. Redistributions in binary form must reproduce the above copyright
 *    notice, this list of conditions and the following disclaimer in
 *    the documentation and/or other materials provided with the
 *    distribution.
 * 3. Neither the name PX4 nor the names of its contributors may be
 *    used to endorse or promote products derived from this software
 *    without specific prior written permission.
 *
 * THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDERS AND CONTRIBUTORS
 * "AS IS" AND ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT
 * LIMITED TO, THE IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS
 * FOR A PARTICULAR PURPOSE ARE DISCLAIMED. IN NO EVENT SHALL THE
 * COPYRIGHT OWNER OR CONTRIBUTORS BE LIABLE FOR ANY DIRECT, INDIRECT,
 * INCIDENTAL, SPECIAL, EXEMPLARY, OR CONSEQUENTIAL DAMAGES (INCLUDING,
 * BUT NOT LIMITED TO, PROCUREMENT OF SUBSTITUTE GOODS OR SERVICES; LOSS
 * OF USE, DATA, OR PROFITS; OR BUSINESS INTERRUPTION) HOWEVER CAUSED
 * AND ON ANY THEORY OF LIABILITY, WHETHER IN CONTRACT, STRICT
 * LIABILITY, OR TORT (INCLUDING NEGLIGENCE OR OTHERWISE) ARISING IN
 * ANY WAY OUT OF THE USE OF THIS SOFTWARE, EVEN IF ADVISED OF THE
 * POSSIBILITY OF SUCH DAMAGE.
 *
 ****************************************************************************/

/**
 * @author Pavel Kirienko <pavel.kirienko@gmail.com>
 */

#pragma once

#include "sensor_bridge.hpp"

#include <com/mag/equipment/ahrs/MagneticFieldStrengthF32.hpp>
#include <px4_platform_common/atomic.h>
#include <uavcan/equipment/ahrs/MagneticFieldStrength.hpp>
#include <uavcan/equipment/ahrs/MagneticFieldStrength2.hpp>

class UavcanMagnetometerBridge : public UavcanSensorBridgeBase
{
public:
	static const char *const NAME;

	UavcanMagnetometerBridge(uavcan::INode &node, NodeInfoPublisher *node_info_publisher);

	const char *get_name() const override { return NAME; }

	int init() override;
	void print_status() const override;

private:

	int init_driver(uavcan_bridge::Channel *channel) override;

	void mag_sub_cb(const uavcan::ReceivedDataStructure<uavcan::equipment::ahrs::MagneticFieldStrength> &msg);
	void mag2_sub_cb(const uavcan::ReceivedDataStructure<uavcan::equipment::ahrs::MagneticFieldStrength2> &msg);

	typedef uavcan::MethodBinder < UavcanMagnetometerBridge *,
		void (UavcanMagnetometerBridge::*)
		(const uavcan::ReceivedDataStructure<uavcan::equipment::ahrs::MagneticFieldStrength> &) >
		MagCbBinder;

	typedef uavcan::MethodBinder < UavcanMagnetometerBridge *,
		void (UavcanMagnetometerBridge::*)
		(const uavcan::ReceivedDataStructure<uavcan::equipment::ahrs::MagneticFieldStrength2> &) >
		Mag2CbBinder;

	using MagF32 = com::mag::equipment::ahrs::MagneticFieldStrengthF32;
	using MagF32Rx = uavcan::ReceivedDataStructure<MagF32>;
	using MagF32CbBinder = uavcan::MethodBinder<UavcanMagnetometerBridge *,
	      void (UavcanMagnetometerBridge::*)(const MagF32Rx &)>;

	void mag_f32_sub_cb(const MagF32Rx &msg);

	uavcan::Subscriber<uavcan::equipment::ahrs::MagneticFieldStrength, MagCbBinder> _sub_mag;
	uavcan::Subscriber<uavcan::equipment::ahrs::MagneticFieldStrength2, Mag2CbBinder> _sub_mag2;
	uavcan::Subscriber<MagF32, MagF32CbBinder> _sub_mag_f32;

	struct F32Identity {
		px4::atomic<uint32_t> device_id{0};
		px4::atomic<uint8_t> sensor_id{0};
		px4::atomic<uint8_t> priority{0};
	};
	F32Identity _f32_identity[ORB_MULTI_MAX_INSTANCES]{};
};
