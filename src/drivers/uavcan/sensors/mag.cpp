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

#include "mag.hpp"

#include <drivers/drv_hrt.h>
#include <inttypes.h>
#include <px4_platform_common/defines.h>
#include <stdio.h>
#include <systemlib/err.h>

#include <lib/drivers/magnetometer/PX4Magnetometer.hpp>

const char *const UavcanMagnetometerBridge::NAME = "mag";

UavcanMagnetometerBridge::UavcanMagnetometerBridge(uavcan::INode &node, NodeInfoPublisher *node_info_publisher) :
	UavcanSensorBridgeBase("uavcan_mag", ORB_ID(sensor_mag), node_info_publisher),
	_sub_mag(node),
	_sub_mag2(node),
	_sub_mag_f32(node)
{
	set_device_type(DRV_MAG_DEVTYPE_UAVCAN);
}

int UavcanMagnetometerBridge::init()
{
	int res = _sub_mag.start(MagCbBinder(this, &UavcanMagnetometerBridge::mag_sub_cb));

	if (res < 0) {
		PX4_ERR("failed to start uavcan sub: %d", res);
		return res;
	}

	int res2 = _sub_mag2.start(Mag2CbBinder(this, &UavcanMagnetometerBridge::mag2_sub_cb));

	if (res2 < 0) {
		PX4_ERR("failed to start uavcan sub2: %d", res2);
		return res2;
	}

	const int res_f32 = _sub_mag_f32.start(MagF32CbBinder(this, &UavcanMagnetometerBridge::mag_f32_sub_cb));

	if (res_f32 < 0) {
		PX4_ERR("failed to start uavcan mag F32 sub: %d", res_f32);
		return res_f32;
	}

	return 0;
}

void UavcanMagnetometerBridge::mag_sub_cb(const
		uavcan::ReceivedDataStructure<uavcan::equipment::ahrs::MagneticFieldStrength> &msg)
{
	uavcan_bridge::Channel *channel = get_channel_for_node(msg.getSrcNodeID().get(), msg.getIfaceIndex());

	if (channel == nullptr) {
		// Something went wrong - no channel to publish on; return
		return;
	}

	// Cast our generic CDev pointer to the sensor-specific driver class
	PX4Magnetometer *mag = (PX4Magnetometer *)channel->h_driver;

	if (mag == nullptr) {
		return;
	}

	// Register magnetometer capability with NodeInfoPublisher after first successful message
	if (_node_info_publisher != nullptr) {
		_node_info_publisher->registerDeviceCapability(msg.getSrcNodeID().get(), mag->get_device_id(),
				NodeInfoPublisher::DeviceCapability::MAGNETOMETER);
	}

	const float x = msg.magnetic_field_ga[0];
	const float y = msg.magnetic_field_ga[1];
	const float z = msg.magnetic_field_ga[2];

	mag->update(hrt_absolute_time(), x, y, z);
}

void
UavcanMagnetometerBridge::mag2_sub_cb(const
				      uavcan::ReceivedDataStructure<uavcan::equipment::ahrs::MagneticFieldStrength2> &msg)
{
	uavcan_bridge::Channel *channel = get_channel_for_node(msg.getSrcNodeID().get(), msg.getIfaceIndex());

	if (channel == nullptr || channel->instance < 0) {
		// Something went wrong - no channel to publish on; return
		return;
	}

	// Cast our generic CDev pointer to the sensor-specific driver class
	PX4Magnetometer *mag = (PX4Magnetometer *)channel->h_driver;

	if (mag == nullptr) {
		return;
	}

	// Register magnetometer capability with NodeInfoPublisher after first successful message
	if (_node_info_publisher != nullptr) {
		_node_info_publisher->registerDeviceCapability(msg.getSrcNodeID().get(),
				mag->get_device_id(),
				NodeInfoPublisher::DeviceCapability::MAGNETOMETER);
	}

	const float x = msg.magnetic_field_ga[0];
	const float y = msg.magnetic_field_ga[1];
	const float z = msg.magnetic_field_ga[2];

	mag->update(hrt_absolute_time(), x, y, z);
}

void UavcanMagnetometerBridge::mag_f32_sub_cb(const MagF32Rx &msg)
{
	const uint8_t sensor_id = msg.sensor_id;
	const uint8_t priority = msg.getPriority().get();
	const float x = msg.magnetic_field_ga[0];
	const float y = msg.magnetic_field_ga[1];
	const float z = msg.magnetic_field_ga[2];

	if (!PX4_ISFINITE(x) || !PX4_ISFINITE(y) || !PX4_ISFINITE(z)) {
		return;
	}

	const auto node_id = msg.getSrcNodeID().get();
	auto *channel = get_channel_for_node(node_id, msg.getIfaceIndex());

	if (channel == nullptr || channel->instance < 0 || channel->h_driver == nullptr) {
		return;
	}

	auto *mag = static_cast<PX4Magnetometer *>(channel->h_driver);
	const uint32_t device_id = mag->get_device_id();
	const auto instance = static_cast<unsigned>(channel->instance);

	if (instance < ORB_MULTI_MAX_INSTANCES) {
		_f32_identity[instance].sensor_id.store(sensor_id);
		_f32_identity[instance].priority.store(priority);
		_f32_identity[instance].device_id.store(device_id);
	}

	if (_node_info_publisher != nullptr) {
		_node_info_publisher->registerDeviceCapability(node_id, device_id,
				NodeInfoPublisher::DeviceCapability::MAGNETOMETER);
	}

	mag->update(hrt_absolute_time(), x, y, z);
}

void UavcanMagnetometerBridge::print_status() const
{
	UavcanSensorBridgeBase::print_status();

	for (unsigned i = 0; i < ORB_MULTI_MAX_INSTANCES; ++i) {
		const uint32_t device_id = _f32_identity[i].device_id.load();

		if (device_id != 0) {
			printf("Bartington F32 instance %u: sensor_id=%u, priority=%u, device_id=%" PRIu32 "\n",
			       i, static_cast<unsigned>(_f32_identity[i].sensor_id.load()),
			       static_cast<unsigned>(_f32_identity[i].priority.load()), device_id);
		}
	}
}

int UavcanMagnetometerBridge::init_driver(uavcan_bridge::Channel *channel)
{
	// Build device ID using node_id and interface index
	uint32_t device_id = make_uavcan_device_id(static_cast<uint8_t>(channel->node_id), channel->iface_index);

	channel->h_driver = new PX4Magnetometer(device_id, ROTATION_NONE);

	if (channel->h_driver == nullptr) {
		return PX4_ERROR;
	}

	PX4Magnetometer *mag = (PX4Magnetometer *)channel->h_driver;

	channel->instance = mag->get_instance();

	if (channel->instance < 0) {
		PX4_ERR("UavcanMag: Unable to get an instance");
		delete mag;
		channel->h_driver = nullptr;
		return PX4_ERROR;
	}

	return PX4_OK;
}
